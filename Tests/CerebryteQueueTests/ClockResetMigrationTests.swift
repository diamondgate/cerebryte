import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Queue migration 9 adds the clock resets the coordinator holds for other nodes and the heartbeats that reported
// each applied (docs/spec/time.md, "Reset"). It only adds two tables that start empty, so a database of the release
// before carries on with every row; going back is by restoring the snapshot taken before it.

/// What queue migration 9 adds, as `objects(of:)` lists it.
let addedByClockResets = [
  "index clock_resets_by_node", "table clock_reset_reports", "table clock_resets",
  "trigger clock_reset_reports_no_delete", "trigger clock_reset_reports_no_replace",
  "trigger clock_reset_reports_no_update", "trigger clock_resets_no_delete",
  "trigger clock_resets_no_replace",
  "trigger clock_resets_no_update", "queue 9",
]

/// The coordinator database of the release before the clock reset: every migration but queue 9 and later. The request
/// floors, which apply before the queue's, stay, though that release had none: the fixture takes no claim or
/// heartbeat before the upgrade, so they stay empty and the restore back carries none.
private let releaseBefore = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: CoordinatorDatabase.kind.migrations.filter { !($0.component == "queue" && $0.version >= 9) },
  replayHolds: CoordinatorDatabase.kind.replayHolds, carriesRosters: true)

private func objects(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT type || ' ' || name FROM sqlite_schema ORDER BY type, name") {
      try $0.text(0)
    }
      + connection.rows(
        "SELECT component || ' ' || version FROM schema_migrations ORDER BY component, version"
      ) { try $0.text(0) }
  }
}

/// A database of the release before, holding a roster and a queued job, its migrations applied at `Fleet.start`.
private func releaseBeforeDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(releaseBefore, in: directory, at: Fleet.start)
  let queue = JobQueue(
    database: database, roster: try storedInAReleaseBefore([fleet.roster], in: database, fleet: fleet),
    clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  return job
}

/// Queue 9 applies after a snapshot, adds only its own objects, and the queue carries on with its job and holds a
/// reset; reopening applies nothing.
@Test(.timeLimit(.minutes(1))) func theClockResetMigrationAppliesToAnExistingCoordinatorDatabase()
  async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(
      after.filter {
        !before.contains($0) && !addedByRequestFloors.contains($0)
          && !addedByPartialReplaceGuards.contains($0) && !addedByRelayAdmission.contains($0)
      } == addedByClockResets)
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 1)
    #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
    let holding = try await queue.holdClockReset(
      try fleet.clockReset(replaces: Fleet.start + 3_600), for: Fleet.mac)
    #expect(holding.isNew)
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// The migration is one transaction: one that fails part way leaves nothing, and applies in full when retried.
@Test(.timeLimit(.minutes(1))) func anInterruptedClockResetMigrationAppliesWhenRetried() async throws {
  let directory = try TemporaryDirectory()
  _ = try await releaseBeforeDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 1)
    try database.withConnection { try $0.execute("CREATE TABLE clock_reset_reports (x INTEGER) STRICT") }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
    let objects = try objects(of: database)
    #expect(!objects.contains("table clock_resets"))
    #expect(!objects.contains("queue 9"))
    try database.withConnection { try $0.execute("DROP TABLE clock_reset_reports") }
  }
  let retried = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(addedByClockResets.allSatisfy(try objects(of: retried).contains))
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and opens the snapshot
/// taken before the migration once it is restored, with its job; the resets held since are gone with it.
@Test(.timeLimit(.minutes(1))) func goingBackFromQueue9IsByTheSnapshotTakenBeforeIt() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    _ = try await queue.loadRoster()
    _ = try await queue.holdClockReset(try fleet.clockReset(replaces: Fleet.start + 3_600), for: Fleet.mac)
  }
  #expect(throws: StorageError.self) {
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  _ = try Snapshots.restore(
    releaseBefore, in: directory.path, snapshot: snapshot, at: Fleet.start + 30, trust: fleet.fleetTrust)
  let back = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 40)
  #expect(try !objects(of: back).contains("table clock_resets"))
  let loaded = try rosterLoadedByAReleaseBefore(from: back, fleet: fleet)
  #expect(loaded.current?.roster.rosterVersion == 1)
  let queue = JobQueue(
    database: back, roster: loaded, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
}
