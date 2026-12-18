import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Queue migration 4 adds the recipients of each job and the prekeys nodes published. It only adds, so a database
// of the release before carries on with its jobs and rosters.

/// The coordinator database of the release before payload sealing.
private let fourthRelease = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: SQLiteReplayStore.migrations + CoordinatorDatabase.queueMigrations.prefix(3)
    + RosterStore.migrations)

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

private let addedBySealing = [
  "index job_recipients_by_node", "index sqlite_autoindex_node_prekeys_1", "table job_recipients",
  "table node_prekeys", "trigger job_recipients_no_update", "queue 4",
]

/// A database of the release before, holding a roster and a queued job: queue 4 applies after a snapshot, leaves
/// everything there as it was, and the queue carries on.
@Test(.timeLimit(.minutes(1))) func theSealingMigrationAppliesToAnExistingCoordinatorDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let queued: JobRecord
  do {
    let database = try StateDatabase.open(fourthRelease, in: directory.path, at: Fleet.start)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
    #expect(try store.adopt(fleet.roster.encoded, onto: nil).adopted)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
    guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
      throw HarnessError.notCreated
    }
    queued = job
  }
  let before = try objects(of: StateDatabase.open(fourthRelease, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(after.filter { !before.contains($0) } == addedBySealing)

    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 1)
    #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
    let prekey = try await queue.publishPrekey(try fleet.publishedPrekey())
    #expect(prekey.held.node == Fleet.mac)
  }

  // Opening again applies nothing and takes no snapshot.
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// A migration that fails part way leaves no table and no ledger entry, and applies in full when retried.
@Test(.timeLimit(.minutes(1))) func anInterruptedSealingMigrationLeavesNoTraceAndAppliesWhenRetried() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(fourthRelease, in: directory.path, at: Fleet.start)
    // Its last table cannot be created, so the migration stops after the others.
    try database.withConnection { try $0.execute("CREATE TABLE node_prekeys (x INTEGER) STRICT") }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  let interrupted = try objects(
    of: StateDatabase.open(fourthRelease, in: directory.path, at: Fleet.start + 20))
  #expect(!interrupted.contains("table job_recipients"))
  #expect(!interrupted.contains("queue 4"))
  do {
    let database = try StateDatabase.open(fourthRelease, in: directory.path, at: Fleet.start + 30)
    try database.withConnection { try $0.execute("DROP TABLE node_prekeys") }
  }
  let retried = try objects(
    of: StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40))
  #expect(addedBySealing.allSatisfy(retried.contains))
}

/// A recipient row names its job's prekey by its 16-byte id and is never changed.
@Test(.timeLimit(.minutes(1))) func recipientsAreKeptAsTheJobWasSubmitted() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.database.withConnection { connection in
    try connection.run(
      "INSERT INTO job_recipients (job_id, node_id, prekey_id) SELECT job_id, 'mac-1', zeroblob(16) FROM jobs"
    )
    #expect(throws: (any Error).self) { try connection.run("UPDATE job_recipients SET node_id = 'mac-2'") }
    #expect(throws: (any Error).self) {
      try connection.run(
        "INSERT INTO job_recipients (job_id, node_id, prekey_id) SELECT job_id, 'mac-2', zeroblob(15) FROM jobs"
      )
    }
  }
  #expect(try harness.scalar("SELECT count(*) FROM job_recipients") == 1)
  #expect(try await harness.job(job.jobID).jobID == job.jobID)
}
