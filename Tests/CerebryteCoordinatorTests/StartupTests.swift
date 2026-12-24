import CerebryteCoordinator
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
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
  logger: Logger = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() },
  enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow,
  nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter
) async throws(CoordinatorStartupError) -> JobQueue {
  try await CoordinatorServer.openQueue(
    stateDirectory: directory.path, clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(),
    alerts: { _ in }, metrics: .forTests(), logger: logger, enrollmentLogWindow: enrollmentLogWindow,
    nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfter
  ).queue
}

/// The settings logged as changed at start.
private func changedSettings(
  enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow,
  nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter
) async throws -> [(Logger.Level, [String: String])] {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  _ = try await open(
    directory, fleet, logger: Logger(label: "test") { _ in log }, enrollmentLogWindow: enrollmentLogWindow,
    nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfter)
  return log.all.filter { $0.1 == "coordinator_setting_changed" }.map { entry in
    (entry.0, entry.2.mapValues { "\($0)" })
  }
}

@Test(.timeLimit(.minutes(1))) func theNodeWithoutPrekeyWaitReachesTheQueue() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let queue = try await open(directory, fleet, nodeWithoutPrekeyAfter: 120)
  #expect(queue.nodeWithoutPrekeyAfter == 120)
}

/// Settings at their defaults, given explicitly or not, log nothing; each other one is a warning naming it.
@Test(.timeLimit(.minutes(1))) func onlySettingsNotAtTheirDefaultAreLoggedAtStart() async throws {
  #expect(try await changedSettings().isEmpty)
  #expect(try await changedSettings(enrollmentLogWindow: 900, nodeWithoutPrekeyAfter: 30).isEmpty)

  let window = try await changedSettings(enrollmentLogWindow: 120)
  #expect(window.map(\.0) == [.warning])
  #expect(
    window.map(\.1) == [["setting": "enrollment_alert_window_seconds", "value": "120", "default": "900"]])

  let wait = try await changedSettings(nodeWithoutPrekeyAfter: 60)
  #expect(
    wait.map(\.1) == [["setting": "node_without_prekey_after_seconds", "value": "60", "default": "30"]])

  let both = try await changedSettings(enrollmentLogWindow: 3_600, nodeWithoutPrekeyAfter: 300)
  #expect(
    both.map { $0.1["setting"] } == ["enrollment_alert_window_seconds", "node_without_prekey_after_seconds"])
}

/// The stale bound of worker reports and their export reach the queue, and each not at its default is logged.
@Test(.timeLimit(.minutes(1))) func theWorkerReportSettingsReachTheQueue() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  let queue = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path, clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(),
    alerts: { _ in }, metrics: .forTests(), logger: Logger(label: "test") { _ in log },
    nodeMetricsStaleAfter: 600,
    exportsNodeReports: false
  ).queue
  #expect(queue.nodeMetricsStaleAfter == 600)
  #expect(!queue.exportsNodeReports)
  #expect(
    log.all.filter { $0.1 == "coordinator_setting_changed" }.map { $0.2.mapValues { "\($0)" } } == [
      ["setting": "node_metrics_stale_after_seconds", "value": "600", "default": "180"],
      ["setting": "metrics_export_node_reports", "value": "off", "default": "on"],
    ])
  let standard = try await open(try stateDirectory(fleet, storing: [fleet.roster]), fleet)
  #expect(standard.nodeMetricsStaleAfter == 180)
  #expect(standard.exportsNodeReports)
}

/// The window of heartbeat exchanges each node's clock offset is estimated from reaches the queue, and is logged when
/// not at its default.
@Test(.timeLimit(.minutes(1))) func theClockOffsetWindowReachesTheQueue() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  let queue = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path, clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(),
    alerts: { _ in }, metrics: .forTests(), logger: Logger(label: "test") { _ in log }, clockOffsetWindow: 4
  ).queue
  #expect(queue.clockOffsets.window == 4)
  #expect(
    log.all.filter { $0.1 == "coordinator_setting_changed" }.map { $0.2.mapValues { "\($0)" } } == [
      ["setting": "clock_offset_window", "value": "4", "default": "8"]
    ])
  let standard = try await open(try stateDirectory(fleet, storing: [fleet.roster]), fleet)
  #expect(standard.clockOffsets.window == 8)
}

/// A window outside its range, which `serve` refuses, is taken as the range's nearer end, and the window in effect is
/// what is logged.
@Test(.timeLimit(.minutes(1))) func aClockOffsetWindowOutOfRangeIsLoggedAsTheOneInEffect() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  let queue = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path,
    clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(), alerts: { _ in },
    metrics: .forTests(), logger: Logger(label: "test") { _ in log }, clockOffsetWindow: 100
  ).queue
  #expect(queue.clockOffsets.window == 32)
  #expect(
    log.all.filter { $0.1 == "coordinator_setting_changed" }.map { $0.2.mapValues { "\($0)" } } == [
      ["setting": "clock_offset_window", "value": "32", "default": "8"]
    ])
}

/// The restart tolerance reaches the queue, each value outside its range, which `serve` refuses, taken as the
/// range's nearer end, and the values in effect are what is logged when not at their defaults.
@Test(.timeLimit(.minutes(1))) func theClockOffsetRestartToleranceReachesTheQueueAndIsLogged() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  let queue = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path,
    clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(), alerts: { _ in },
    metrics: .forTests(), logger: Logger(label: "test") { _ in log }, clockOffsetRestartFloor: 0,
    clockOffsetRestartDriftPPM: 200
  ).queue
  #expect(queue.clockOffsets.tolerance.floorMilliseconds == 1)
  #expect(queue.clockOffsets.tolerance.driftPartsPerMillion == 200)
  #expect(
    log.all.filter { $0.1 == "coordinator_setting_changed" }.map { $0.2.mapValues { "\($0)" } } == [
      ["setting": "clock_offset_restart_floor_milliseconds", "value": "1", "default": "5"],
      ["setting": "clock_offset_restart_drift_ppm", "value": "200", "default": "500"],
    ])
  let standard = try await open(try stateDirectory(fleet, storing: [fleet.roster]), fleet)
  #expect(standard.clockOffsets.tolerance.floorMilliseconds == 5)
  #expect(standard.clockOffsets.tolerance.driftPartsPerMillion == 500)
}

/// The clock offset limits reach the queue, each within its range, and those not at their defaults are logged as the
/// queue takes them.
@Test(.timeLimit(.minutes(1))) func theClockOffsetLimitsReachTheQueueAndAreLogged() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  var limits = ClockOffsetLimitSettings()
  limits.refuseMilliseconds = 8_000
  limits.samples = 50
  limits.refusedSharePercent = 80
  let queue = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path,
    clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(), alerts: { _ in },
    metrics: .forTests(), logger: Logger(label: "test") { _ in log }, clockOffsetLimits: limits
  ).queue
  #expect(queue.clockOffsetLimits.refuseMilliseconds == 8_000)
  #expect(queue.clockOffsetLimits.samples == 20)
  #expect(
    log.all.filter { $0.1 == "coordinator_setting_changed" }.map { $0.2.mapValues { "\($0)" } } == [
      ["setting": "clock_offset_refuse_milliseconds", "value": "8000", "default": "5000"],
      ["setting": "clock_offset_samples", "value": "20", "default": "3"],
      ["setting": "clock_offset_refused_share_percent", "value": "80", "default": "50"],
    ])
  let standard = try await open(try stateDirectory(fleet, storing: [fleet.roster]), fleet)
  #expect(standard.clockOffsetLimits == .defaults)
}

@Test(.timeLimit(.minutes(1))) func theUnmeasuredTimeReachesTheQueueAndIsLogged() async throws {
  let fleet = try Fleet()
  let directory = try stateDirectory(fleet, storing: [fleet.roster])
  let log = CapturedLog()
  let queue = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path,
    clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(), alerts: { _ in },
    metrics: .forTests(), logger: Logger(label: "test") { _ in log }, clockUnmeasuredAfter: 120
  ).queue
  #expect(queue.clockUnmeasuredAfter == 120)
  #expect(
    log.all.filter { $0.1 == "coordinator_setting_changed" }.map { $0.2.mapValues { "\($0)" } } == [
      ["setting": "clock_offset_unmeasured_after_seconds", "value": "120", "default": "60"]
    ])
  let standard = try await open(try stateDirectory(fleet, storing: [fleet.roster]), fleet)
  #expect(standard.clockUnmeasuredAfter == 60)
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
    } == "canceled submitter_not_active")
}

private enum StartupTestError: Error { case notCreated }
