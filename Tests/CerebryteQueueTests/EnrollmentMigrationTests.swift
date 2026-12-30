import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Queue migration 5 adds enrollment routing: the authority's prekey, the token slots and the requests. It only adds,
// so a database of the release before carries on with its jobs, rosters and prekeys; going back is a restore of the
// snapshot taken before it.

/// The coordinator database of the release before enrollment routing.
private let fifthRelease = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: SQLiteReplayStore.migrations + Array(CoordinatorDatabase.queueMigrations.prefix(4))
    + Array(RosterStore.migrations.prefix(1)))

/// What queue migration 5 adds, as `objects(of:)` lists it.
let addedByEnrollment = [
  "index enrollment_requests_by_receipt", "index sqlite_autoindex_enrollment_requests_1",
  "index sqlite_autoindex_enrollment_requests_2", "index sqlite_autoindex_enrollment_tokens_1",
  "table enrollment_prekey", "table enrollment_requests", "table enrollment_tokens",
  "trigger enrollment_requests_keep_their_envelope", "queue 5",
]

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

/// A database of the release before holding a roster, a queued job and a node's prekey.
private func fifthReleaseDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(fifthRelease, in: directory, at: Fleet.start)
  let queue = JobQueue(
    database: database, roster: try storedInAReleaseBefore([fleet.roster], in: database, fleet: fleet),
    clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.publishPrekey(try fleet.publishedPrekey())
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  return job
}

/// Queue 5 applies after a snapshot, leaves everything there as it was, and the queue carries on and routes
/// enrollment; opening again applies nothing and takes no snapshot.
@Test(.timeLimit(.minutes(1))) func theEnrollmentMigrationAppliesToAnExistingCoordinatorDatabase()
  async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await fifthReleaseDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(fifthRelease, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    let later = [
      addedByCoordinatorIdentity, addedByReplaceRefusal, addedByRefusedSeconds, addedByClockMigration,
      addedByClockResets, addedByRequestFloors, addedByPartialReplaceGuards, addedByRelayAdmission,
      addedByClockSpells, addedByStepAdopted,
    ]
    .flatMap { $0 }
    #expect(after.filter { !before.contains($0) && !later.contains($0) } == addedByEnrollment)

    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 1)
    #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
    let scene = try EnrollmentScene(fleet: fleet)
    _ = try await queue.publishEnrollmentPrekey(scene.prekeyObject)
    #expect(try await queue.enrollmentAuthority()?.prekey == scene.prekeyObject)
    try await queue.sweep()
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// A migration that fails part way leaves no table and no ledger entry, and applies in full when retried. The clock's
/// migration, which applies first, stays applied.
@Test(.timeLimit(.minutes(1))) func anInterruptedEnrollmentMigrationLeavesNoTraceAndAppliesWhenRetried()
  async throws
{
  let directory = try TemporaryDirectory()
  _ = try await fifthReleaseDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(fifthRelease, in: directory.path, at: Fleet.start + 1)
    // Its last table cannot be created, so the migration stops after the others.
    try database.withConnection { try $0.execute("CREATE TABLE enrollment_requests (x INTEGER) STRICT") }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  let interrupted = try objects(
    of: StateDatabase.open(withClockMigration(fifthRelease), in: directory.path, at: Fleet.start + 20))
  #expect(interrupted.contains("clock 1"))
  #expect(!interrupted.contains("table enrollment_prekey"))
  #expect(!interrupted.contains("table enrollment_tokens"))
  #expect(!interrupted.contains("queue 5"))
  do {
    let database = try StateDatabase.open(
      withClockMigration(fifthRelease), in: directory.path, at: Fleet.start + 30)
    try database.withConnection { try $0.execute("DROP TABLE enrollment_requests") }
  }
  let retried = try objects(
    of: StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40))
  #expect(addedByEnrollment.allSatisfy(retried.contains))
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and opens the
/// snapshot taken before the migration once it is restored, with its jobs, rosters and prekeys as they were.
@Test(.timeLimit(.minutes(1))) func restoringThePreMigrationSnapshotGoesBackToTheReleaseBefore() async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await fifthReleaseDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(fifthRelease, in: directory.path, at: Fleet.start + 5))
  do {
    // The release that added the migration went back by a restore; the clock migration after it, which a restore
    // never drops, is left out (ClockMigrationTests).
    let database = try StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 10)
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    _ = try await queue.loadRoster()
    _ = try await queue.publishEnrollmentPrekey(try EnrollmentScene(fleet: fleet).prekeyObject)
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(fifthRelease, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  _ = try Snapshots.restore(
    fifthRelease, in: directory.path, snapshot: snapshot, at: Fleet.start + 30, trust: fleet.fleetTrust)
  let restored = try StateDatabase.open(fifthRelease, in: directory.path, at: Fleet.start + 40)
  #expect(try objects(of: restored) == before)
  let loaded = try rosterLoadedByAReleaseBefore(from: restored, fleet: fleet)
  #expect(loaded.current?.roster.rosterVersion == 1)
  let queue = JobQueue(
    database: restored, roster: loaded, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
}
