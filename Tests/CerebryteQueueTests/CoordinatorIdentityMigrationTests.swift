import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Queue migration 6 adds the coordinator's pinned identity. It only adds, so a database of the release before carries
// on with its jobs, rosters, prekeys and enrollment routing; going back is a restore of the snapshot taken before it.

/// The coordinator database of the release before the coordinator's identity.
private let sixthRelease = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: SQLiteReplayStore.migrations + Array(CoordinatorDatabase.queueMigrations.prefix(5))
    + Array(RosterStore.migrations.prefix(1)))

/// What queue migration 6 adds, as `objects(of:)` lists it.
let addedByCoordinatorIdentity = [
  "table coordinator_identity", "trigger coordinator_identity_no_delete",
  "trigger coordinator_identity_no_replace", "trigger coordinator_identity_no_update", "queue 6",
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

/// A database of the release before holding a roster, a queued job, a node's prekey and the authority's prekey.
private func sixthReleaseDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(sixthRelease, in: directory, at: Fleet.start)
  let queue = JobQueue(
    database: database, roster: try storedInAReleaseBefore([fleet.roster], in: database, fleet: fleet),
    clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.publishPrekey(try fleet.publishedPrekey())
  _ = try await queue.publishEnrollmentPrekey(try EnrollmentScene(fleet: fleet).prekeyObject)
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  return job
}

private let requestID = UUID(
  uuid: (0x2A, 0x2B, 0x3C, 0x4D, 0x5E, 0x6F, 0x4A, 0x1B, 0x8C, 0x2D, 0x3E, 0x4F, 0x5A, 0x6B, 0x7C, 0x8D))

/// Queue 6 applies after a snapshot, leaves everything there as it was, and the queue carries on with no identity
/// pinned until the coordinator enrolls; opening again applies nothing and takes no snapshot.
@Test(.timeLimit(.minutes(1))) func theIdentityMigrationAppliesToAnExistingCoordinatorDatabase() async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await sixthReleaseDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(sixthRelease, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(
      after.filter {
        !before.contains($0)
          && ![
            addedByReplaceRefusal, addedByRefusedSeconds, addedByClockMigration, addedByClockResets,
            addedByRequestFloors, addedByPartialReplaceGuards, addedByRelayAdmission, addedByClockSpells,
            addedByStepAdopted,
          ].joined().contains($0)
      }
        == addedByCoordinatorIdentity)

    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 1)
    #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
    #expect(try await queue.enrollmentAuthority() != nil)
    #expect(try await queue.coordinatorIdentity() == nil)
    #expect(
      isPinned(
        try await queue.pinCoordinatorIdentity(
          nodeID: Fleet.mac, publicKey: fleet.key(Fleet.mac).publicKey, requestID: requestID)))
    try await queue.sweep()
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// A migration that fails part way leaves no table and no ledger entry, and applies in full when retried. The clock's
/// migration, which applies first, stays applied.
@Test(.timeLimit(.minutes(1))) func anInterruptedIdentityMigrationLeavesNoTraceAndAppliesWhenRetried()
  async throws
{
  let directory = try TemporaryDirectory()
  _ = try await sixthReleaseDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(sixthRelease, in: directory.path, at: Fleet.start + 1)
    // Its second trigger cannot be created, so the migration stops after the table and the first trigger.
    try database.withConnection {
      try $0.execute(
        "CREATE TRIGGER coordinator_identity_no_delete BEFORE DELETE ON jobs BEGIN SELECT 1; END")
    }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  let interrupted = try objects(
    of: StateDatabase.open(withClockMigration(sixthRelease), in: directory.path, at: Fleet.start + 20))
  #expect(interrupted.contains("clock 1"))
  #expect(!interrupted.contains("table coordinator_identity"))
  #expect(!interrupted.contains("trigger coordinator_identity_no_update"))
  #expect(!interrupted.contains("trigger coordinator_identity_no_replace"))
  #expect(!interrupted.contains("queue 6"))
  do {
    let database = try StateDatabase.open(
      withClockMigration(sixthRelease), in: directory.path, at: Fleet.start + 30)
    try database.withConnection { try $0.execute("DROP TRIGGER coordinator_identity_no_delete") }
  }
  let retried = try objects(
    of: StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40))
  #expect(addedByCoordinatorIdentity.allSatisfy(retried.contains))
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and opens the
/// snapshot taken before the migration once it is restored, with its jobs and rosters as they were. The identity
/// pinned since is not in it: the coordinator enrolls again.
@Test(.timeLimit(.minutes(1))) func restoringThePreIdentitySnapshotGoesBackToTheReleaseBefore() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued = try await sixthReleaseDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(sixthRelease, in: directory.path, at: Fleet.start + 5))
  do {
    // The release that added the migration went back by a restore; the clock migration after it, which a restore
    // never drops, is left out (ClockMigrationTests).
    let database = try StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 10)
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    _ = try await queue.loadRoster()
    #expect(
      isPinned(
        try await queue.pinCoordinatorIdentity(
          nodeID: Fleet.mac, publicKey: fleet.key(Fleet.mac).publicKey, requestID: requestID)))
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(sixthRelease, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  _ = try Snapshots.restore(
    sixthRelease, in: directory.path, snapshot: snapshot, at: Fleet.start + 30, trust: fleet.fleetTrust)
  let restored = try StateDatabase.open(sixthRelease, in: directory.path, at: Fleet.start + 40)
  #expect(try objects(of: restored) == before)
  let loaded = try rosterLoadedByAReleaseBefore(from: restored, fleet: fleet)
  #expect(loaded.current?.roster.rosterVersion == 1)
  let queue = JobQueue(
    database: restored, roster: loaded, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
}

private func isPinned(_ pinning: CoordinatorPinning) -> Bool {
  guard case .pinned = pinning else { return false }
  return true
}
