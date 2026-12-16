import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

/// The coordinator database as an earlier engine left it: the replay store only, before the queue existed.
private let replayOnly = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: SQLiteReplayStore.migrations)

/// A state directory whose newest snapshot predates `spec`: the replay-only database, upgraded (which
/// snapshots it), then `spec` submitted and run to success. Returns the heartbeat the node sent meanwhile.
private func stateDirectoryAfterRunning(
  _ spec: Data, fleet: Fleet, before restore: (Database) throws -> Void = { _ in }
) async throws -> (TemporaryDirectory, heartbeat: Data) {
  let directory = try TemporaryDirectory()
  let now = fleet.clock.unixSeconds
  do { _ = try StateDatabase.open(replayOnly, in: directory.path, at: now) }
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: now)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
  guard case .created(let job) = try await queue.submit(spec) else { throw HarnessError.notCreated }
  let heartbeat = try fleet.heartbeat()
  _ = try await queue.heartbeat(heartbeat)
  guard case .offer(let offer) = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
  _ = try await queue.start(try fleet.start(job.jobID, attempt: offer.attempt), jobID: job.jobID, attempt: 1)
  _ = try await queue.report(
    try fleet.result(job.jobID, attempt: 1, outcome: .succeeded), jobID: job.jobID, attempt: 1)
  try restore(database)
  return (directory, heartbeat)
}

/// Restores the newest snapshot and reopens the queue on it.
private func restoring(_ directory: TemporaryDirectory, fleet: Fleet) throws -> (Database, JobQueue) {
  fleet.clock.advance(by: 10)
  let result = try Snapshots.restore(
    CoordinatorDatabase.kind, in: directory.path, snapshot: nil, at: fleet.clock.unixSeconds)
  #expect(result.restored.hasSuffix("-pre-migration.sqlite"))
  // Reopening migrates the restored database again, snapshotting it first.
  fleet.clock.advance(by: 10)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
  return (database, queue)
}

private func resubmitAfterRestoring(_ spec: Data, in directory: TemporaryDirectory, fleet: Fleet) async throws
{
  let (database, queue) = try restoring(directory, fleet: fleet)
  // The restored database never saw the job, but the object stays spent.
  await expectRejection(.object(.replayed)) { try await queue.submit(spec) }
  #expect(try database.withConnection { try $0.row("SELECT count(*) FROM jobs") { try $0.integer(0) } } == 0)
}

@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheReplayRecordsOfObjectsAcceptedSince() async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec()
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet)
  try await resubmitAfterRestoring(spec, in: directory, fleet: fleet)
}

@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheReplayRecordsOfEveryObjectTypeNotOnlyJobSpecs()
  async throws
{
  let fleet = try Fleet()
  let (directory, heartbeat) = try await stateDirectoryAfterRunning(try fleet.jobSpec(), fleet: fleet)
  let (_, queue) = try restoring(directory, fleet: fleet)
  // No job holds a heartbeat's unique id: only the carried replay record keeps it spent.
  await expectRejection(.object(.replayed)) { try await queue.heartbeat(heartbeat) }
}

@Test(.timeLimit(.minutes(1))) func aRestoreHoldsEveryJobsUniqueIDEvenWithoutItsReplayRecord() async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec()
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet) { database in
    // Only the job itself is left to say the object was accepted.
    try database.withConnection { try $0.run("DELETE FROM replay_entries") }
  }
  try await resubmitAfterRestoring(spec, in: directory, fleet: fleet)
}

@Test(.timeLimit(.minutes(1))) func aRestoreHoldsNothingForAJobWhoseSpecHasExpired() async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec(lifetime: 300)
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet)
  // Past the spec's expiry and the clock tolerance: a copy would be refused as expired anyway.
  fleet.clock.advance(by: 300 + Double(SignedObjectVerifier.clockTolerance))
  let (database, _) = try restoring(directory, fleet: fleet)
  let uniqueID = try SignedObject(parsing: spec).header.uniqueID.bytes
  #expect(
    try database.withConnection {
      try $0.row("SELECT count(*) FROM replay_entries WHERE unique_id = ?1", [.blob(uniqueID)]) {
        try $0.integer(0)
      }
    } == 0)
}
