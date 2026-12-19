import CerebryteCoordinator
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

/// A coordinator state directory with the fleet's trust file, and `rosters` stored as if published.
private func stateDirectory(
  _ fleet: Fleet, storing rosters: [VerifiedRoster], checkpoint: Bool = true
) throws -> TemporaryDirectory {
  let directory = try TemporaryDirectory()
  try fleet.writeTrustFile(in: directory.path)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
  let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  let adopted = store.adopt(sequence: rosters.map(\.encoded), onto: nil)
  #expect(adopted.refusal == nil)
  if checkpoint, let held = adopted.held {
    _ = try store.adoptCheckpoint(try fleet.checkpoint(of: held.head), onto: held)
  }
  return directory
}

private func open(
  _ directory: TemporaryDirectory, _ fleet: Fleet,
  enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow
) async throws(CoordinatorStartupError) -> JobQueue {
  try await CoordinatorServer.openQueue(
    stateDirectory: directory.path, clock: fleet.clock, sleeper: ManualSleepClock(), alerts: { _ in },
    enrollmentLogWindow: enrollmentLogWindow)
}

@Test(.timeLimit(.minutes(1))) func theEnrollmentLogWindowReachesTheQueue() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let queue = try await open(directory, fleet, enrollmentLogWindow: 120)
  #expect(queue.enrollmentRefusalToLog("malformed") == 0)
  #expect(queue.enrollmentRefusalToLog("malformed") == nil)
  // Well within the default window, so only the window opened with lets the next one through.
  fleet.clock.advance(by: 120)
  #expect(queue.enrollmentRefusalToLog("malformed") == 1)
}

@Test(.timeLimit(.minutes(1))) func theCoordinatorStartsOnItsStoredChainsHead() async throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.minimumEngineVersion = "0.1.2" }
  let directory = try stateDirectory(fleet, storing: [fleet.roster, second])
  let queue = try await open(directory, fleet)
  // Signed requests are checked under version 2, and its policy was logged at start, before any request.
  let state = try await queue.schedulingState(for: Fleet.laptop)
  #expect(state.rosterVersion == 2)
  guard case .created = try await queue.submit(try fleet.jobSpec()) else {
    throw StartupTestError.notCreated
  }
}

@Test(.timeLimit(.minutes(1))) func policyEventsAreLoggedAtStartNotAtTheFirstRequest() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  _ = try await open(directory, fleet)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(
    try database.withConnection { connection in
      try connection.rows("SELECT reason FROM scheduling_policy_events") { try $0.text(0) }
    } == ["baseline"])
}

@Test(.timeLimit(.minutes(1))) func anEmptyStoreStartsWithNoRoster() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [])
  let queue = try await open(directory, fleet)
  await #expect(throws: QueueRejection.rosterUnavailable) { try await queue.submit(try fleet.jobSpec()) }
}

@Test(.timeLimit(.minutes(1))) func theCoordinatorDoesNotStartWithoutItsTrustFile() async throws {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  await #expect(
    throws: CoordinatorStartupError.trust(.missing(path: "\(directory.path)/fleet-trust.json"))
  ) { try await open(directory, fleet) }
}

@Test(.timeLimit(.minutes(1))) func aStoredChainThatFailsStopsTheStart() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  // The trust file now names another fleet's development key: the stored genesis no longer verifies.
  try FileManager.default.removeItem(atPath: "\(directory.path)/fleet-trust.json")
  try Fleet(keys: .fresh).writeTrustFile(in: directory.path)
  await #expect(
    throws: CoordinatorStartupError.rosterLoad(
      RosterLoadError(version: 1, reason: .refused(.object(.invalidSignature))))
  ) { try await open(directory, fleet) }
}

/// A roster stored before a crash, with its suspension not yet applied: the start applies it.
@Test(.timeLimit(.minutes(1))) func theStartDropsTheQueuedJobsOfSuspendedSubmitters() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let queued: JobRecord
  do {
    let queue = try await open(directory, fleet)
    guard case .created(let job) = try await queue.submit(try fleet.jobSpec(by: Fleet.agent)) else {
      throw StartupTestError.notCreated
    }
    queued = job
  }
  let suspending = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.agent {
      document.identities[index].status = .suspended
    }
  }
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
    #expect(try store.adopt(suspending.encoded, onto: try store.load().held).adopted)
  }
  _ = try await open(directory, fleet)
  // The submitter is suspended, so it can no longer read its job; the database says what happened.
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(
    try database.withConnection { connection in
      try connection.row(
        "SELECT state || ' ' || state_reason FROM jobs WHERE lower(hex(job_id)) = ?1", [.text(queued.jobID)]
      ) { try $0.text(0) }
    } == "cancelled submitter_not_active")
}

private enum StartupTestError: Error { case notCreated }
