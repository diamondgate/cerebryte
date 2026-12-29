import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Queue migration 8 adds to each attempt the guarded seconds the coordinator refused new work while it ran, by which
// its runtime deadline is pushed out (docs/spec/time.md). It ships with the clock migration, and only adds a column
// that starts at 0, so a database of the release before carries on with its running attempts' deadlines as they
// were; going back is by a copy of the state directory, as for the clock migration.

/// What queue migration 8 adds, as `objects(of:)` lists it: a column, which is no object.
let addedByRefusedSeconds = ["queue 8"]

/// The coordinator database of the release before the clock guard: neither queue 8 nor the clock's migration. The
/// request floors stay, though that release had none: this engine's queue, which writes the fixture, raises a node's
/// latest time in them with every claim and heartbeat it takes.
private let releaseBefore = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: CoordinatorDatabase.kind.migrations.filter {
    $0.component != "clock" && !($0.component == "queue" && $0.version >= 8)
  })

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

/// A database of the release before, its migrations applied at `Fleet.start`, holding a job started on the Mac then.
private func releaseBeforeDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(releaseBefore, in: directory, at: Fleet.start)
  // This engine's queue, which writes the fixture, reads queue 8's column as it answers with a running job, so the
  // column is there only while the fixture is written.
  try database.withConnection {
    try $0.execute("ALTER TABLE attempts ADD COLUMN refused_seconds INTEGER NOT NULL DEFAULT 0")
  }
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests())
  guard case .created(let created) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  _ = try await queue.heartbeat(try fleet.heartbeat())
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
  let started = try await queue.start(
    try fleet.start(created.jobID, attempt: 1), jobID: created.jobID, attempt: 1)
  try database.withConnection { try $0.execute("ALTER TABLE attempts DROP COLUMN refused_seconds") }
  return started
}

/// Queue 8 applies after a snapshot, with the clock's migration, adding nothing else; the running attempt's deadline
/// is as it was, and reopening applies nothing.
@Test(.timeLimit(.minutes(1))) func theRefusedSecondsMigrationAppliesToAnExistingCoordinatorDatabase()
  async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let running = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(
      after.filter {
        !before.contains($0) && !addedByClockMigration.contains($0) && !addedByClockResets.contains($0)
          && !addedByRequestFloors.contains($0) && !addedByPartialReplaceGuards.contains($0)
          && !addedByRelayAdmission.contains($0) && !addedByClockSpells.contains($0)
          && !addedByStepAdopted.contains($0)
      } == addedByRefusedSeconds)
    #expect(
      try database.withConnection { connection in
        try connection.rows("SELECT refused_seconds FROM attempts") { try $0.integer(0) }
      } == [0])
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    let deadline = Fleet.start + Fleet.defaultSchedule.maxRuntimeSeconds + QueuePolicy().runtimeGrace
    fleet.clock.advance(by: TimeInterval(deadline - Fleet.start))
    _ = try await queue.heartbeat(
      try fleet.heartbeat(running: [AttemptReference(jobID: running.jobID, attempt: 1)]))
    try await queue.sweep()
    #expect(try await queue.job(running.jobID, for: Fleet.laptop).state == .running)
    fleet.clock.advance(by: 1)
    try await queue.sweep()
    #expect(try await queue.job(running.jobID, for: Fleet.laptop).stateReason == .runtimeExceeded)
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 2_000)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// The clock's migration applies before queue 8, so it seeds the mark from when the release before last migrated,
/// not from the upgrade's own rows: a coordinator upgraded an hour later starts unconfirmed, at that mark.
@Test(.timeLimit(.minutes(1))) func anUpgradeSeedsTheMarkFromTheReleaseBefore() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  _ = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  fleet.clock.advance(by: 3_600)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 3_600)
  let clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
  #expect(clockGuard.status.state == .unconfirmed)
  #expect(clockGuard.status.highWater == Fleet.start)
}

/// The two migrations apply each in its own transaction: when queue 8 fails, the clock's, applied first, stays
/// applied, and the next open applies queue 8 alone.
@Test(.timeLimit(.minutes(1))) func anUpgradeInterruptedAfterTheClockMigrationAppliesTheRestWhenRetried()
  async throws
{
  let directory = try TemporaryDirectory()
  _ = try await releaseBeforeDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 1)
    try database.withConnection { try $0.execute("ALTER TABLE attempts ADD COLUMN refused_seconds INTEGER") }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  do {
    let database = try StateDatabase.open(
      withClockMigration(releaseBefore), in: directory.path, at: Fleet.start + 20)
    let objects = try objects(of: database)
    #expect(objects.contains("clock 1"))
    #expect(!objects.contains("queue 8"))
    try database.withConnection { try $0.execute("ALTER TABLE attempts DROP COLUMN refused_seconds") }
  }
  let retried = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect((addedByRefusedSeconds + addedByClockMigration).allSatisfy(try objects(of: retried).contains))
}

/// Going back: the release before refuses the migrated database, and a copy of the state directory taken before the
/// upgrade, put back, opens in it with its running job.
@Test(.timeLimit(.minutes(1))) func goingBackFromQueue8IsByACopyOfTheStateDirectory() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let running = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let copy = try TemporaryDirectory()
  let copied = URL(fileURLWithPath: copy.path).appendingPathComponent("state")
  try FileManager.default.copyItem(at: URL(fileURLWithPath: directory.path), to: copied)
  _ = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(throws: StorageError.self) {
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
  }
  let back = try StateDatabase.open(releaseBefore, in: copied.path, at: Fleet.start + 30)
  #expect(try !objects(of: back).contains("queue 8"))
  // As while the fixture was written: this engine's queue reads it here.
  try back.withConnection {
    try $0.execute("ALTER TABLE attempts ADD COLUMN refused_seconds INTEGER NOT NULL DEFAULT 0")
  }
  let queue = JobQueue(
    database: back, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests())
  #expect(try await queue.job(running.jobID, for: Fleet.laptop) == running)
}
