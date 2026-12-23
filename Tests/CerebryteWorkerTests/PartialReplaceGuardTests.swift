import CerebryteJobs
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// The attempts and the outbox guard only some of their updates; they refuse a replace on every key, and an update
// that gives a row a key another row holds (worker migration 3): either would delete that other row without firing a
// trigger. The migration only adds triggers, so a worker database of the release before carries on with every row.

/// The worker database of the release before: every migration but worker 3.
private let releaseBefore = DatabaseKind(
  name: WorkerDatabase.kind.name, applicationID: WorkerDatabase.applicationID,
  migrations: WorkerDatabase.kind.migrations.filter { !($0.component == "worker" && $0.version >= 3) })

/// What worker migration 3 adds, as `objects(of:)` lists it.
private let addedByPartialReplaceGuards = [
  "trigger attempts_no_replace", "trigger attempts_no_replacing_update", "trigger outbox_no_replace",
  "trigger outbox_no_replacing_update", "worker 3",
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

private let attempts: StaticString = """
  SELECT json_array(rowid, hex(job_id), attempt, phase, admitted_at) FROM attempts ORDER BY rowid
  """

private let outbox: StaticString = """
  SELECT json_array(rowid, job_id, attempt, outcome, hex(object), queued_at, answered_at) FROM outbox ORDER BY rowid
  """

private func rows(of database: Database) throws -> [[String]] {
  try database.withConnection { connection in
    try [attempts, outbox].map { rows in try connection.rows(rows) { try $0.text(0) } }
  }
}

private func result(of jobID: String, object: UInt8 = 1) -> OutboxEntry {
  OutboxEntry(
    reference: AttemptReference(jobID: jobID, attempt: 1), outcome: .succeeded, exitCode: 0, reason: nil,
    object: Data([object]), queuedAt: Fleet.start)
}

/// Records an attempt of each of two jobs and queues a result for each, as the worker does.
private func seedAttemptsAndResults(in database: Database) throws {
  try database.withConnection { connection throws in
    for jobID in [sampleJobID, otherJobID] {
      let admitted = try connection.insertAttempt(sampleAttempt(jobID: jobID))
      let queued = try connection.enqueue(result(of: jobID))
      #expect(admitted && queued)
    }
  }
}

/// Worker migration 3 applies after a snapshot, adds only its triggers and keeps every row; the worker's own writes
/// carry on, a second result for an attempt still changes nothing, and every key is closed.
@Test(.timeLimit(.minutes(1))) func thePartialReplaceGuardsApplyToAnExistingWorkerDatabase() throws {
  let directory = try TemporaryDirectory()
  let before: (objects: [String], rows: [[String]])
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start)
    try seedAttemptsAndResults(in: database)
    #expect(
      try database.withConnection { try keysOpenToReplace(in: $0) } == [
        "attempts (job_id, attempt)", "attempts (rowid)", "attempts (job_id, attempt) on update",
        "attempts (rowid) on update", "outbox (job_id, attempt)", "outbox (rowid)",
        "outbox (job_id, attempt) on update", "outbox (rowid) on update",
      ])
    before = (try objects(of: database), try rows(of: database))
  }
  let after: [String]
  do {
    let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(WorkerDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.objects.allSatisfy(after.contains))
    #expect(after.filter { !before.objects.contains($0) } == addedByPartialReplaceGuards)
    #expect(try rows(of: database) == before.rows)
    #expect(try database.withConnection { try keysOpenToReplace(in: $0) } == [])
    try database.withConnection { connection throws in
      let secondResult = try connection.enqueue(result(of: sampleJobID, object: 2))
      let laterAttempt = try connection.insertAttempt(sampleAttempt(number: 2, jobID: sampleJobID))
      let sameAttemptAgain = try connection.insertAttempt(sampleAttempt(number: 2, jobID: sampleJobID))
      #expect(!secondResult)
      #expect(laterAttempt)
      #expect(!sameAttemptAgain)
      try connection.markAnswered(AttemptReference(jobID: otherJobID, attempt: 1), answer: "accepted", at: 0)
    }
  }
  let reopened = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(WorkerDatabase.kind, in: directory.path).count == 1)
}

/// The migration is one transaction: one that fails part way leaves none of its triggers and no ledger entry, and it
/// applies in full when retried.
@Test(.timeLimit(.minutes(1))) func anInterruptedWorkerPartialReplaceGuardMigrationAppliesWhenRetried() throws
{
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start)
    try seedAttemptsAndResults(in: database)
    // Its last trigger cannot be created, so the migration stops after the others.
    try database.withConnection {
      try $0.execute("CREATE TRIGGER outbox_no_replace BEFORE DELETE ON node BEGIN SELECT 1; END")
    }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
    let interrupted = try objects(of: database)
    #expect(!interrupted.contains("trigger attempts_no_replace"))
    #expect(!interrupted.contains("worker 3"))
    try database.withConnection { try $0.execute("DROP TRIGGER outbox_no_replace") }
  }
  let retried = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 30)
  #expect(addedByPartialReplaceGuards.allSatisfy(try objects(of: retried).contains))
  #expect(try retried.withConnection { try keysOpenToReplace(in: $0) } == [])
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and opens a copy of the
/// state directory taken before the upgrade, with every row as it was.
@Test(.timeLimit(.minutes(1))) func goingBackFromTheWorkersPartialReplaceGuardsIsByACopyOfTheStateDirectory()
  throws
{
  let directory = try TemporaryDirectory()
  let before: [[String]]
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start)
    try seedAttemptsAndResults(in: database)
    before = try rows(of: database)
  }
  let copy = try TemporaryDirectory()
  let copied = URL(fileURLWithPath: copy.path).appendingPathComponent("state")
  try FileManager.default.copyItem(at: URL(fileURLWithPath: directory.path), to: copied)
  _ = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(throws: StorageError.schemaNewerThanEngine(component: "worker", version: 3)) {
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
  }
  let back = try StateDatabase.open(releaseBefore, in: copied.path, at: Fleet.start + 30)
  #expect(try !objects(of: back).contains("worker 3"))
  #expect(try rows(of: back) == before)
}

/// The attempts and the outbox refuse an insert that conflicts on any of their keys, whatever its conflict clause,
/// and an update onto another row's key, leaving their rows as they were.
@Test(.timeLimit(.minutes(1))) func theAttemptsAndTheOutboxRefuseAReplace() throws {
  let database = try inMemoryWorkerDatabase()
  try seedAttemptsAndResults(in: database)
  let cases: [(statement: StaticString, rows: StaticString, refusal: String)] = [
    (
      "INSERT OR REPLACE INTO attempts SELECT * FROM attempts LIMIT 1", attempts,
      "an attempt is never replaced"
    ),
    ("REPLACE INTO attempts SELECT * FROM attempts LIMIT 1", attempts, "an attempt is never replaced"),
    (
      "INSERT OR IGNORE INTO attempts SELECT * FROM attempts LIMIT 1", attempts,
      "an attempt is never replaced"
    ),
    (
      """
      INSERT OR REPLACE INTO attempts (rowid, job_id, attempt, spec, submitter, job_class, retry_safety,
        max_runtime_seconds, spec_expires_at, memory_bytes, cpu_millis, gpus, macos_vm_slots, phase, admitted_at,
        offer_expires_at)
      SELECT rowid, job_id, attempt + 5, spec, submitter, job_class, retry_safety, max_runtime_seconds,
        spec_expires_at, memory_bytes, cpu_millis, gpus, macos_vm_slots, phase, admitted_at, offer_expires_at
      FROM attempts LIMIT 1
      """, attempts, "an attempt is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE attempts SET (job_id, attempt) = (SELECT job_id, attempt FROM attempts ORDER BY rowid LIMIT 1)
      WHERE rowid = (SELECT max(rowid) FROM attempts)
      """, attempts, "an attempt is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE attempts SET rowid = (SELECT min(rowid) FROM attempts)
      WHERE rowid = (SELECT max(rowid) FROM attempts)
      """, attempts, "an attempt is never replaced"
    ),
    ("INSERT OR REPLACE INTO outbox SELECT * FROM outbox LIMIT 1", outbox, "a result is never replaced"),
    ("REPLACE INTO outbox SELECT * FROM outbox LIMIT 1", outbox, "a result is never replaced"),
    ("INSERT OR IGNORE INTO outbox SELECT * FROM outbox LIMIT 1", outbox, "a result is never replaced"),
    (
      """
      INSERT OR REPLACE INTO outbox (rowid, job_id, attempt, outcome, object, queued_at)
      SELECT rowid, job_id, attempt + 5, outcome, object, queued_at FROM outbox LIMIT 1
      """, outbox, "a result is never replaced"
    ),
    (
      """
      UPDATE OR REPLACE outbox SET (job_id, attempt) = (SELECT job_id, attempt FROM outbox ORDER BY rowid LIMIT 1)
      WHERE rowid = (SELECT max(rowid) FROM outbox)
      """, outbox, "a result is never replaced"
    ),
    (
      "UPDATE OR REPLACE outbox SET rowid = (SELECT min(rowid) FROM outbox) WHERE rowid = (SELECT max(rowid) FROM outbox)",
      outbox, "a result is never replaced"
    ),
  ]
  for (statement, rows, refusal) in cases {
    #expect(try outcome(of: statement, in: database, rows: rows) == .refused(refusal), "\(statement)")
  }
}
