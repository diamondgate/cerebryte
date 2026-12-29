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
  migrations: SQLiteReplayStore.migrations + Array(CoordinatorDatabase.queueMigrations.prefix(3))
    + Array(RosterStore.migrations.prefix(1)))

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

/// Queues `spec` as a release before payload sealing did, which recorded no recipients: the job and its first event.
/// Answers the job id.
func queueAsBeforeSealing(_ spec: Data, in database: Database, at now: Int64) throws -> String {
  let object = try SignedObject(parsing: spec)
  let header = object.header
  guard case .rosterKey(let submitter) = header.signer else { throw HarnessError.notCreated }
  let job = JobRow(
    id: object.contentHash, submitter: submitter,
    uniqueID: withUnsafeBytes(of: header.uniqueID.uuid) { Data($0) },
    spec: spec, schedule: try StrictJSONBody.decode(JobSpecBody.self, from: object.body).validated(),
    issuedAt: header.issuedAt, expiresAt: header.expiresAt, submittedAt: now, notBefore: now, state: .queued,
    stateReason: .submittedUnderDevelopmentKey, infrastructureRetries: 0, cancelObject: nil, rosterVersion: 1)
  try database.withConnection { connection in
    try connection.insertJob(job)
    try connection.appendEvent(
      job: job.id, at: now, from: nil, to: .queued, attempt: nil, node: nil, reason: job.stateReason)
  }
  return job.id.lowercaseHex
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
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    let jobID = try queueAsBeforeSealing(try fleet.jobSpec(), in: database, at: Fleet.start)
    queued = try await queue.job(jobID, for: Fleet.laptop)
  }
  let before = try objects(of: StateDatabase.open(fourthRelease, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    let later = [
      addedByEnrollment, addedByCoordinatorIdentity, addedByReplaceRefusal, addedByRefusedSeconds,
      addedByClockMigration, addedByClockResets, addedByRequestFloors, addedByPartialReplaceGuards,
      addedByRelayAdmission, addedByClockSpells, addedByStepAdopted,
    ]
    .flatMap { $0 }
    #expect(after.filter { !before.contains($0) && !later.contains($0) } == addedBySealing)

    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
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

/// A job queued before payload sealing has no recipients (docs/operations.md, "Snapshots"): it is never offered, is
/// raised once as `job_without_recipient`, and expires with its spec.
@Test(.timeLimit(.minutes(1))) func aJobQueuedBeforeSealingIsNeverOfferedAndWaitsOutItsExpiry() async throws {
  let harness = try Harness()
  let jobID = try queueAsBeforeSealing(
    try harness.fleet.jobSpec(lifetime: 600), in: harness.database, at: harness.clock.unixSeconds)
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  try await harness.sweep(after: 1)
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  try await harness.sweep(after: 1)
  let raised = harness.alerts.everything.filter { $0 == .jobWithoutRecipient(jobID: jobID) }
  #expect(raised.count == 1)
  try await harness.sweep(after: 600)
  #expect(try await harness.queue.job(jobID, for: Fleet.laptop).state == .expired)
}

/// A migration that fails part way leaves no table and no ledger entry, and applies in full when retried. The clock's
/// migration, which applies first, stays applied.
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
    of: StateDatabase.open(withClockMigration(fourthRelease), in: directory.path, at: Fleet.start + 20))
  #expect(interrupted.contains("clock 1"))
  #expect(!interrupted.contains("table job_recipients"))
  #expect(!interrupted.contains("queue 4"))
  do {
    let database = try StateDatabase.open(
      withClockMigration(fourthRelease), in: directory.path, at: Fleet.start + 30)
    try database.withConnection { try $0.execute("DROP TABLE node_prekeys") }
  }
  let retried = try objects(
    of: StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40))
  #expect(addedBySealing.allSatisfy(retried.contains))
}

/// A job's recipients are stored with it, as its box names them, each prekey by its 16-byte id, and are never
/// changed.
@Test(.timeLimit(.minutes(1))) func recipientsAreKeptAsTheJobWasSubmitted() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let expected = try Fleet.nodes.sorted().map {
    JobRecipient(node: $0, prekeyID: try harness.fleet.standingPrekey(for: $0).prekeyID)
  }
  let jobID = try #require(Data(lowercaseHex: job.jobID, count: 32))
  #expect(try harness.database.withConnection { try $0.recipients(of: jobID) } == expected)
  try harness.database.withConnection { connection in
    #expect(throws: (any Error).self) { try connection.run("UPDATE job_recipients SET node_id = 'mac-9'") }
    #expect(throws: (any Error).self) {
      try connection.run(
        "INSERT INTO job_recipients (job_id, node_id, prekey_id) SELECT job_id, 'mac-9', zeroblob(15) FROM jobs"
      )
    }
  }
  #expect(try harness.scalar("SELECT count(*) FROM job_recipients") == 4)
  #expect(try await harness.job(job.jobID).jobID == job.jobID)
}
