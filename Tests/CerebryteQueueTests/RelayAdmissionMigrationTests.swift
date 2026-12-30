import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Queue migration 12 adds the one slot of the relay admission record. It only adds, so a database of the release
// before carries on with its jobs and rosters, holding no record until one is published; going back is a restore of
// the snapshot taken before it.

/// What queue migration 12 adds, as `objects(of:)` lists it.
let addedByRelayAdmission = ["table relay_admission", "queue 12"]

/// The coordinator database of the release before: every migration but queue 12.
private let releaseBefore = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: CoordinatorDatabase.kind.migrations.filter { !($0.component == "queue" && $0.version >= 12) },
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

/// A database of the release before, holding a roster that names a relay and a queued job.
private func releaseBeforeDatabase(
  in directory: String, fleet: Fleet
) async throws -> (JobRecord, VerifiedRoster) {
  let database = try StateDatabase.open(releaseBefore, in: directory, at: Fleet.start)
  let relay = try fleet.relayRoster(after: fleet.roster)
  let held = try storedInAReleaseBefore([fleet.roster, relay], in: database, fleet: fleet)
  let queue = JobQueue(
    database: database, roster: held, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.publishPrekey(try fleet.publishedPrekey())
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  return (job, relay)
}

/// Queue 12 applies after a snapshot and adds only its table; the queue carries on holding no record, keeps one once
/// published, and reopening applies nothing and takes no snapshot.
@Test(.timeLimit(.minutes(1)))
func theRelayAdmissionMigrationAppliesToAnExistingCoordinatorDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let (job, relay) = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  let record = try fleet.relayAdmission(of: relay)
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(after.filter { !before.contains($0) } == addedByRelayAdmission)

    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 2)
    #expect(try await queue.job(job.jobID, for: Fleet.laptop) == job)
    #expect(await queue.heldRelayAdmission() == nil)
    #expect(try await queue.publishRelayAdmission(record).kept)
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
  let queue = JobQueue(
    database: reopened, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
    sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.loadRoster()
  #expect(await queue.heldRelayAdmission() == record)
}

/// The release before refuses the migrated database, and opens the snapshot taken before the migration once it is
/// restored, as it was, with no relay admission table.
@Test(.timeLimit(.minutes(1)))
func restoringThePreRelayAdmissionSnapshotGoesBackToTheReleaseBefore() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let (job, _) = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let before = try objects(of: StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5))
  _ = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(throws: StorageError.schemaNewerThanEngine(component: "queue", version: 12)) {
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  _ = try Snapshots.restore(
    releaseBefore, in: directory.path, snapshot: snapshot, at: Fleet.start + 30, trust: fleet.fleetTrust)
  let restored = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 40)
  #expect(try objects(of: restored) == before)
  let loaded = try rosterLoadedByAReleaseBefore(from: restored, fleet: fleet)
  #expect(loaded.current?.roster.rosterVersion == 2)
  let queue = JobQueue(
    database: restored, roster: loaded, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.job(job.jobID, for: Fleet.laptop) == job)
}
