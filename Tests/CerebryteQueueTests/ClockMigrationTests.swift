import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Clock migration 1 adds the backwards-clock guard's mark and its event log, the mark seeded from the latest time a
// migration was applied. It only adds, so a database of the release before carries on with every row; but a restore
// never drops a mark, so going back is a copy of the state directory taken before the upgrade.

/// The coordinator database of the release before the clock guard: every migration but the clock's.
let releaseBeforeClock = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: CoordinatorDatabase.kind.migrations.filter { $0.component != "clock" })

/// `release` and the migrations an upgrade from it applies first, right after the replay store's: the clock's, and
/// the request floors' when it has none.
func withClockMigration(_ release: DatabaseKind) -> DatabaseKind {
  let replay = release.migrations.prefix { $0.component == "replay" }
  let rest = release.migrations.dropFirst(replay.count)
  let floors = rest.contains { $0.component == "request_floor" } ? [] : RequestFloorStore.migrations
  return DatabaseKind(
    name: release.name, applicationID: release.applicationID,
    migrations: Array(replay) + ClockMarkStore.migrations + floors + Array(rest),
    replayHolds: release.replayHolds,
    carriesRosters: release.carriesRosters)
}

/// What clock migration 1 adds, as `objects(of:)` lists it.
let addedByClockMigration = [
  "table clock_events", "table clock_mark", "trigger clock_events_no_delete",
  "trigger clock_events_no_replace",
  "trigger clock_events_no_update", "trigger clock_mark_lowered_only_by_a_reset",
  "trigger clock_mark_no_delete",
  "trigger clock_mark_no_replace", "trigger clock_mark_quarantined_only_by_its_events", "clock 1",
]

/// What clock migration 2 adds, as `objects(of:)` lists it, besides the event log's new column.
let addedByClockSpells = [
  "table clock_spell", "trigger clock_spell_never_lowered", "trigger clock_spell_no_replace", "clock 2",
]

/// What clock migration 3 adds, as `objects(of:)` lists it: its ledger row. The event log it rebuilds has the same
/// objects.
let addedByStepAdopted = ["clock 3"]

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

private func highWater(in database: Database) throws -> Int64? {
  try database.withConnection { connection in
    try connection.row("SELECT high_water FROM clock_mark WHERE slot = 1") { try $0.integer(0) }
  }
}

/// A database of the release before, holding a roster and a queued job, its migrations applied at `Fleet.start`.
private func releaseBeforeClockDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(releaseBeforeClock, in: directory, at: Fleet.start)
  let queue = JobQueue(
    database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
    sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.publishRoster(fleet.roster.encoded)
  _ = try await queue.publishPrekey(try fleet.publishedPrekey())
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  return job
}

/// The clock migration applies after a snapshot, adds only its own objects, and seeds the mark from the time the
/// release before last migrated, not from the upgrade's; the queue carries on, and reopening applies nothing.
@Test(.timeLimit(.minutes(1))) func theClockMigrationAppliesToAnExistingCoordinatorDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await releaseBeforeClockDatabase(in: directory.path, fleet: fleet)
  let before = try objects(
    of: StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(
      after.filter {
        !before.contains($0) && !addedByClockSpells.contains($0) && !addedByStepAdopted.contains($0)
      } == addedByClockMigration)
    #expect(try highWater(in: database) == Fleet.start)
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 1)
    #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
    try await queue.sweep()
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// A new coordinator database is stamped with the clock migration last, so its mark is the time it was made.
@Test(.timeLimit(.minutes(1))) func aNewCoordinatorDatabaseMarksTheTimeItWasMade() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 7)
  #expect(try highWater(in: database) == Fleet.start + 7)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).isEmpty)
}

/// A migration that fails part way leaves no table, no mark and no ledger entry, and applies in full when retried.
@Test(.timeLimit(.minutes(1))) func anInterruptedClockMigrationLeavesNoTraceAndAppliesWhenRetried()
  async throws
{
  let directory = try TemporaryDirectory()
  _ = try await releaseBeforeClockDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 1)
    // Its last trigger cannot be created, so the migration stops after the tables, the mark and the others.
    try database.withConnection {
      try $0.execute("CREATE TRIGGER clock_events_no_replace BEFORE DELETE ON jobs BEGIN SELECT 1; END")
    }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  let interrupted = try objects(
    of: StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 20))
  #expect(!interrupted.contains("table clock_mark"))
  #expect(!interrupted.contains("table clock_events"))
  #expect(!interrupted.contains("clock 1"))
  do {
    let database = try StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 30)
    try database.withConnection { try $0.execute("DROP TRIGGER clock_events_no_replace") }
  }
  let retried = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(addedByClockMigration.allSatisfy(try objects(of: retried).contains))
  #expect(try highWater(in: retried) == Fleet.start)
}

/// Going back: the release before refuses the migrated database, and the snapshot taken before the migration is
/// not restored over it, as that would drop the mark; the live database is left as it was. A copy of the state
/// directory taken before the upgrade, put back, opens in the release before with its job.
@Test(.timeLimit(.minutes(1))) func goingBackFromTheClockMigrationIsByACopyNotARestore() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await releaseBeforeClockDatabase(in: directory.path, fleet: fleet)
  let copy = try TemporaryDirectory()
  let copied = URL(fileURLWithPath: copy.path).appendingPathComponent("state")
  try FileManager.default.copyItem(at: URL(fileURLWithPath: directory.path), to: copied)
  let migrated: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    migrated = try objects(of: database)
  }
  #expect(throws: StorageError.schemaNewerThanEngine(component: "clock", version: 1)) {
    try StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  for (offset, kind) in [releaseBeforeClock, CoordinatorDatabase.kind].enumerated() {
    #expect(throws: StorageError.restoreWouldDropClockMark) {
      try Snapshots.restore(
        kind, in: directory.path, snapshot: snapshot, at: Fleet.start + 30 + Int64(offset),
        trust: fleet.fleetTrust)
    }
  }
  let live = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(try objects(of: live) == migrated)
  #expect(try highWater(in: live) == Fleet.start)

  let back = try StateDatabase.open(releaseBeforeClock, in: copied.path, at: Fleet.start + 50)
  #expect(try !objects(of: back).contains("table clock_mark"))
  let queue = JobQueue(
    database: back, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
    sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.loadRoster().held?.head.rosterVersion == 1)
  #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
}

/// The first start after the upgrade finds the system clock past the seeded mark with no boot clock beside it to
/// tell the time passed from a step, so the guard starts unconfirmed.
@Test(.timeLimit(.minutes(1))) func theFirstStartAfterTheClockMigrationIsUnconfirmed() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  _ = try await releaseBeforeClockDatabase(in: directory.path, fleet: fleet)
  fleet.clock.advance(by: 600)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  let clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
  #expect(clockGuard.status.state == .unconfirmed)
  #expect(clockGuard.status.state.refusesWork)
}

/// No table of the coordinator's database has a foreign key into the clock event log, so clock migration 3 drops the
/// old log with no row of another table pointing at it.
@Test(.timeLimit(.minutes(1))) func noCoordinatorTableHasAForeignKeyIntoTheClockEventLog() throws {
  let keys = try inMemoryCoordinatorDatabase().withConnection { connection in
    try connection.rows(
      """
      SELECT sqlite_schema.name || ' ' || key."table" FROM sqlite_schema, pragma_foreign_key_list(sqlite_schema.name) AS key
      WHERE sqlite_schema.type = 'table'
      """
    ) { try $0.text(0) }
  }
  #expect(!keys.isEmpty)
  #expect(!keys.contains { $0.hasSuffix(" clock_events") })
}
