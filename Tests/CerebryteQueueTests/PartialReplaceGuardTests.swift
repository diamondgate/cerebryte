import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// The tables that guard only some of their updates (jobs, attempts, job_recipients, enrollment_requests) refuse a
// replace on every key, and an update that gives a row a key another row holds (queue migration 11): either would
// delete that other row without firing a trigger, past the guard on its updates. The migration only adds triggers,
// so a database of the release before carries on with every row.

/// What queue migration 11 adds, as `objects(of:)` lists it.
let addedByPartialReplaceGuards = [
  "trigger attempts_no_replace", "trigger attempts_no_replacing_update",
  "trigger enrollment_requests_no_replace",
  "trigger enrollment_requests_no_replacing_update", "trigger job_recipients_no_replace",
  "trigger jobs_no_replace",
  "trigger jobs_no_replacing_update", "queue 11",
]

/// The coordinator database of the release before: every migration but queue 11.
private let releaseBefore = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: CoordinatorDatabase.kind.migrations.filter { !($0.component == "queue" && $0.version >= 11) },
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

private let jobs: StaticString = """
  SELECT json_array(rowid, hex(job_id), submitter, hex(unique_id), state, state_reason) FROM jobs ORDER BY rowid
  """

private let attempts: StaticString = """
  SELECT json_array(rowid, hex(job_id), number, node_id, hex(claim_unique_id), state) FROM attempts ORDER BY rowid
  """

private let recipients: StaticString = """
  SELECT json_array(hex(job_id), node_id, hex(prekey_id)) FROM job_recipients ORDER BY job_id, node_id
  """

private let enrollmentRequests: StaticString = """
  SELECT json_array(rowid, hex(request_id), hex(token_id), received_at) FROM enrollment_requests ORDER BY rowid
  """

/// The rows of each table the migration guards.
private func rows(of database: Database) throws -> [[String]] {
  try database.withConnection { connection in
    try [jobs, attempts, recipients, enrollmentRequests].map { rows in
      try connection.rows(rows) { try $0.text(0) }
    }
  }
}

/// Seeds two enrollment requests, as the coordinator stores them.
private func seedEnrollmentRequests(in database: Database) throws {
  try database.withConnection { connection in
    for request in [UUID(), UUID()] {
      try connection.insertEnrollmentRequest(
        request, tokenID: UUID(), envelope: Data([1]), at: Fleet.start, expiresAt: Fleet.start + 300)
    }
  }
}

/// A database of the release before, holding a job offered to `mac-1` and its recipients, and two enrollment
/// requests.
private func releaseBeforeDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(releaseBefore, in: directory, at: Fleet.start)
  let queue = JobQueue(
    database: database, roster: try storedInAReleaseBefore([fleet.roster], in: database, fleet: fleet),
    clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.publishPrekey(try fleet.publishedPrekey())
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  _ = try await queue.heartbeat(try fleet.heartbeat())
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
  try seedEnrollmentRequests(in: database)
  return job
}

/// Queue 11 applies after a snapshot, adds only its triggers and keeps every row; the queue carries on, every key of
/// the tables it guards is closed, and reopening applies nothing and takes no snapshot.
@Test(.timeLimit(.minutes(1))) func thePartialReplaceGuardsApplyToAnExistingCoordinatorDatabase() async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let job = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let before: (objects: [String], rows: [[String]])
  do {
    let earlier = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5)
    before = (try objects(of: earlier), try rows(of: earlier))
  }
  #expect(before.rows.allSatisfy { !$0.isEmpty })
  #expect(
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 6).withConnection {
      try keysOpenToReplace(in: $0)
    } == [
      "attempts (job_id, number)", "attempts (node_id, claim_unique_id)", "attempts (rowid)",
      "attempts (job_id, number) on update", "attempts (node_id, claim_unique_id) on update",
      "attempts (rowid) on update", "enrollment_requests (request_id)", "enrollment_requests (token_id)",
      "enrollment_requests (rowid)", "enrollment_requests (rowid) on update",
      "job_recipients (job_id, node_id)",
      "jobs (job_id)", "jobs (submitter, unique_id)", "jobs (rowid)", "jobs (job_id) on update",
      "jobs (submitter, unique_id) on update", "jobs (rowid) on update",
    ])
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.objects.allSatisfy(after.contains))
    #expect(
      after.filter { !before.objects.contains($0) && !addedByRelayAdmission.contains($0) }
        == addedByPartialReplaceGuards)
    #expect(try rows(of: database) == before.rows)
    #expect(try database.withConnection { try keysOpenToReplace(in: $0) } == [])

    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    _ = try await queue.loadRoster()
    #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .assigned)
    _ = try await queue.start(try fleet.start(job.jobID, attempt: 1), jobID: job.jobID, attempt: 1)
    let reported = try await queue.report(
      try fleet.result(job.jobID, attempt: 1, outcome: .succeeded), jobID: job.jobID, attempt: 1)
    #expect(reported.state == .succeeded)
    guard case .created = try await queue.submit(try fleet.jobSpec()) else { throw HarnessError.notCreated }
    try seedEnrollmentRequests(in: database)
    try await queue.sweep()
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// The migration is one transaction: one that fails part way leaves none of its triggers and no ledger entry, and it
/// applies in full when retried.
@Test(.timeLimit(.minutes(1)))
func anInterruptedPartialReplaceGuardMigrationLeavesNoTraceAndAppliesWhenRetried()
  async throws
{
  let directory = try TemporaryDirectory()
  _ = try await releaseBeforeDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 1)
    // Its last trigger cannot be created, so the migration stops after the others.
    try database.withConnection {
      try $0.execute(
        "CREATE TRIGGER enrollment_requests_no_replace BEFORE DELETE ON nodes BEGIN SELECT 1; END")
    }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
    let interrupted = try objects(of: database)
    #expect(!interrupted.contains("trigger jobs_no_replace"))
    #expect(!interrupted.contains("queue 11"))
    try database.withConnection { try $0.execute("DROP TRIGGER enrollment_requests_no_replace") }
  }
  let retried = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(addedByPartialReplaceGuards.allSatisfy(try objects(of: retried).contains))
  #expect(try retried.withConnection { try keysOpenToReplace(in: $0) } == [])
}

/// The jobs, attempts and recipients of a queue with two running jobs, and two enrollment requests.
private func runningHarness() async throws -> Harness {
  let harness = try Harness()
  _ = try await harness.running(on: Fleet.mac)
  _ = try await harness.running(on: Fleet.otherMac)
  try seedEnrollmentRequests(in: harness.database)
  return harness
}

/// Each guarded table refuses an insert that conflicts on any of its keys, whatever its conflict clause, and leaves its
/// rows as they were. No engine path writes them with one: an insert-or-ignore is refused as a replace is.
@Test(.timeLimit(.minutes(1))) func eachPartlyGuardedTableRefusesAConflictingInsert() async throws {
  let harness = try await runningHarness()
  let cases: [(statement: StaticString, rows: StaticString, refusal: String)] = [
    (
      "INSERT OR REPLACE INTO jobs SELECT * FROM jobs LIMIT 1", jobs, "a job is never replaced"
    ),
    ("REPLACE INTO jobs SELECT * FROM jobs LIMIT 1", jobs, "a job is never replaced"),
    ("INSERT OR IGNORE INTO jobs SELECT * FROM jobs LIMIT 1", jobs, "a job is never replaced"),
    (
      """
      INSERT OR REPLACE INTO jobs (rowid, job_id, submitter, unique_id, spec, job_class, band, node_labels,
        memory_bytes, cpu_millis, gpus, macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at,
        submitted_at, roster_version, not_before, state, state_reason, infrastructure_retries)
      SELECT rowid, randomblob(32), submitter, randomblob(16), spec, job_class, band, node_labels, memory_bytes,
        cpu_millis, gpus, macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at, submitted_at,
        roster_version, not_before, state, state_reason, infrastructure_retries
      FROM jobs LIMIT 1
      """, jobs, "a job is never replaced"
    ),
    (
      "INSERT OR REPLACE INTO attempts SELECT * FROM attempts LIMIT 1", attempts,
      "an attempt is never replaced"
    ),
    (
      """
      INSERT OR REPLACE INTO attempts (job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at)
      SELECT job_id, number + 1, node_id, randomblob(16), 'offered', offered_at, offer_expires_at FROM attempts
      LIMIT 1
      """, attempts, "an attempt is never replaced"
    ),
    (
      "INSERT OR REPLACE INTO job_recipients SELECT * FROM job_recipients LIMIT 1", recipients,
      "job_recipients never change"
    ),
    (
      "INSERT OR REPLACE INTO enrollment_requests SELECT * FROM enrollment_requests LIMIT 1",
      enrollmentRequests,
      "an enrollment request is never replaced"
    ),
    (
      """
      INSERT OR REPLACE INTO enrollment_requests (request_id, token_id, envelope, received_at, expires_at)
      SELECT randomblob(16), token_id, envelope, received_at, expires_at FROM enrollment_requests LIMIT 1
      """, enrollmentRequests, "an enrollment request is never replaced"
    ),
  ]
  for (statement, rows, refusal) in cases {
    #expect(try outcome(of: statement, in: harness.database, rows: rows) == .refused(refusal), "\(statement)")
  }
}

/// Each guarded table that allows some updates refuses one that gives a row a key another row holds, and leaves its
/// rows as they were: an attempt moved to a job that has a live attempt of its own included.
@Test(.timeLimit(.minutes(1))) func eachPartlyGuardedTableRefusesAnUpdateOntoAnotherRowsKey() async throws {
  let harness = try await runningHarness()
  let cases: [(statement: StaticString, rows: StaticString, refusal: String)] = [
    (
      "UPDATE OR REPLACE jobs SET job_id = (SELECT min(job_id) FROM jobs) WHERE job_id = (SELECT max(job_id) FROM jobs)",
      jobs, "a job is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE jobs SET (submitter, unique_id) = (SELECT submitter, unique_id FROM jobs ORDER BY rowid LIMIT 1)
      WHERE rowid = (SELECT max(rowid) FROM jobs)
      """, jobs, "a job is never replaced"
    ),
    (
      "UPDATE OR REPLACE jobs SET rowid = (SELECT min(rowid) FROM jobs) WHERE rowid = (SELECT max(rowid) FROM jobs)",
      jobs, "a job is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE attempts SET (job_id, number) = (SELECT job_id, number FROM attempts ORDER BY rowid LIMIT 1)
      WHERE rowid = (SELECT max(rowid) FROM attempts)
      """, attempts, "an attempt is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE attempts SET job_id = (SELECT job_id FROM attempts ORDER BY rowid LIMIT 1), number = 99
      WHERE rowid = (SELECT max(rowid) FROM attempts)
      """, attempts, "an attempt is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE attempts
      SET (node_id, claim_unique_id) = (SELECT node_id, claim_unique_id FROM attempts ORDER BY rowid LIMIT 1)
      WHERE rowid = (SELECT max(rowid) FROM attempts)
      """, attempts, "an attempt is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE attempts SET rowid = (SELECT min(rowid) FROM attempts)
      WHERE rowid = (SELECT max(rowid) FROM attempts)
      """, attempts, "an attempt is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE enrollment_requests SET rowid = (SELECT min(rowid) FROM enrollment_requests)
      WHERE rowid = (SELECT max(rowid) FROM enrollment_requests)
      """, enrollmentRequests, "an enrollment request is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE enrollment_requests
      SET token_id = (SELECT token_id FROM enrollment_requests ORDER BY rowid LIMIT 1)
      WHERE rowid = (SELECT max(rowid) FROM enrollment_requests)
      """, enrollmentRequests, "an enrollment request changes only to take its response"
    ),
  ]
  for (statement, rows, refusal) in cases {
    #expect(try outcome(of: statement, in: harness.database, rows: rows) == .refused(refusal), "\(statement)")
  }
}

/// The guards refuse only conflicts: the queue's own writes to the same tables carry on, and an update that keeps a
/// row's keys passes.
@Test(.timeLimit(.minutes(1))) func theGuardsLeaveTheQueuesOwnWritesAlone() async throws {
  let harness = try Harness()
  let offer = try await harness.running(on: Fleet.mac)
  let reported = try await harness.report(offer, .succeeded)
  #expect(reported.state == .succeeded)
  let next = try await harness.running(on: Fleet.mac)
  #expect(try await harness.job(next.jobID).state == .running)
  try harness.database.withConnection { connection in
    try connection.execute("UPDATE jobs SET not_before = not_before WHERE state = 'running'")
    try connection.execute(
      "UPDATE attempts SET offer_expires_at = offer_expires_at + 1 WHERE state = 'running'")
  }
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and opens the snapshot
/// taken before the migration once it is restored, with every row of the tables it guards as it was. The snapshot
/// already holds the clock mark and the request floors, so the restore carries them forward rather than refusing.
@Test(.timeLimit(.minutes(1))) func restoringThePrePartialReplaceGuardSnapshotGoesBackToTheReleaseBefore()
  async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let job = try await releaseBeforeDatabase(in: directory.path, fleet: fleet)
  let before: (objects: [String], rows: [[String]])
  do {
    let earlier = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5)
    before = (try objects(of: earlier), try rows(of: earlier))
  }
  _ = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(throws: StorageError.schemaNewerThanEngine(component: "queue", version: 11)) {
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  _ = try Snapshots.restore(
    releaseBefore, in: directory.path, snapshot: snapshot, at: Fleet.start + 30, trust: fleet.fleetTrust)
  let restored = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 40)
  #expect(try objects(of: restored) == before.objects)
  #expect(try rows(of: restored) == before.rows)
  let loaded = try rosterLoadedByAReleaseBefore(from: restored, fleet: fleet)
  #expect(loaded.current?.roster.rosterVersion == 1)
  let queue = JobQueue(
    database: restored, roster: loaded, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .assigned)
}
