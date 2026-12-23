import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

// The worker's SQL. Every function runs on a connection the caller holds, usually inside a transaction.

/// An attempt this worker admitted, as it recorded it.
struct WorkerAttempt: Equatable, Sendable {
  let reference: AttemptReference
  /// The exact signed job-spec bytes it was admitted on.
  let spec: Data
  let submitter: String
  let jobClass: String
  let retrySafety: RetrySafety
  let maxRuntimeSeconds: Int64
  /// Unix seconds: the spec's own expiry.
  let specExpiresAt: Int64
  let resources: Resources
  var phase: AttemptPhase
  let admittedAt: Int64
  let offerExpiresAt: Int64
  var toldStartedAt: Int64?
  var executingAt: Int64?
  var endedAt: Int64?
  /// The content hash of the cancel this worker obeyed for this attempt.
  var cancelHash: Data?

  init(
    reference: AttemptReference, spec: Data, submitter: String, jobClass: String, retrySafety: RetrySafety,
    maxRuntimeSeconds: Int64, specExpiresAt: Int64, resources: Resources, phase: AttemptPhase,
    admittedAt: Int64, offerExpiresAt: Int64, toldStartedAt: Int64? = nil, executingAt: Int64? = nil,
    endedAt: Int64? = nil, cancelHash: Data? = nil
  ) {
    self.reference = reference
    self.spec = spec
    self.submitter = submitter
    self.jobClass = jobClass
    self.retrySafety = retrySafety
    self.maxRuntimeSeconds = maxRuntimeSeconds
    self.specExpiresAt = specExpiresAt
    self.resources = resources
    self.phase = phase
    self.admittedAt = admittedAt
    self.offerExpiresAt = offerExpiresAt
    self.toldStartedAt = toldStartedAt
    self.executingAt = executingAt
    self.endedAt = endedAt
    self.cancelHash = cancelHash
  }
}

/// A signed `attempt-result` waiting for the coordinator's answer. The job id is as offered: a refusal answers
/// an offer whose job id may not be its spec's content hash.
struct OutboxEntry: Equatable, Sendable {
  let reference: AttemptReference
  let outcome: Outcome
  let exitCode: Int64?
  let reason: String?
  /// Re-signed when it expires before an answer.
  var object: Data
  let queuedAt: Int64
}

/// A row of the worker's append-only event log.
struct WorkerEvent: Equatable, Sendable {
  let at: Int64
  let reference: AttemptReference?
  let event: WorkerEventKind
  let reason: String
}

/// The stable tokens of the worker's event log.
enum WorkerEventKind: String, Sendable {
  case admitted
  case refused
  case dropped
  case toldStarted = "told_started"
  case executing
  case finished
  /// The coordinator answered the attempt's result.
  case reported
  /// Stopped on the coordinator's word, for a newer attempt or another node.
  case fenced
  case cancelObeyed = "cancel_obeyed"
  /// A relayed cancel that failed verification: the run goes on.
  case cancelRefused = "cancel_refused"
  /// An object accepted under the development roster or key: recorded every time.
  case developmentKeyAccepted = "development_key_accepted"
  /// The coordinator holds the prekey named in the reason.
  case prekeyPublished = "prekey_published"
  /// The private prekey named in the reason was deleted.
  case prekeyDeleted = "prekey_deleted"
  /// The worker enrolled, answering the request named in the reason.
  case enrollmentCompleted = "enrollment_completed"
}

/// A value read from the database that the schema should have made impossible.
struct CorruptRow: Error {}

private func decoded<Value: RawRepresentable>(_ raw: String) throws -> Value where Value.RawValue == String {
  guard let value = Value(rawValue: raw) else { throw CorruptRow() }
  return value
}

/// A job id as stored: the 32 bytes its lowercase hex names; nil when it names none.
func storedJobID(_ jobID: String) -> Data? { Data(lowercaseHex: jobID, count: 32) }

extension Connection {
  // MARK: Attempts

  /// Records an admitted attempt, re-checking the job's history in the same statement: only above every attempt
  /// of the job recorded here, and never after a side-effects attempt of it began executing here or while one
  /// that may still run lasts. False, recording nothing, when the history no longer allows it.
  func insertAttempt(_ attempt: WorkerAttempt) throws -> Bool {
    guard let jobID = storedJobID(attempt.reference.jobID) else { throw CorruptRow() }
    try run(
      """
      INSERT INTO attempts (job_id, attempt, spec, submitter, job_class, retry_safety, max_runtime_seconds,
        spec_expires_at, memory_bytes, cpu_millis, gpus, macos_vm_slots, phase, admitted_at, offer_expires_at,
        told_started_at, executing_at, ended_at, cancel_hash)
      SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19
      WHERE NOT EXISTS (
        SELECT 1 FROM attempts WHERE job_id = ?1
          AND (attempt >= ?2 OR (retry_safety = 'side_effects' AND (executing_at IS NOT NULL
            OR phase IN ('admitted', 'start_requested', 'told_started', 'executing')))))
      """,
      [
        .blob(jobID), .integer(attempt.reference.attempt), .blob(attempt.spec), .text(attempt.submitter),
        .text(attempt.jobClass), .text(attempt.retrySafety.rawValue), .integer(attempt.maxRuntimeSeconds),
        .integer(attempt.specExpiresAt), .integer(attempt.resources.memoryBytes),
        .integer(attempt.resources.cpuMillis), .integer(attempt.resources.gpus),
        .integer(attempt.resources.macosVMSlots), .text(attempt.phase.rawValue), .integer(attempt.admittedAt),
        .integer(attempt.offerExpiresAt), attempt.toldStartedAt.map(SQLiteValue.integer) ?? .null,
        attempt.executingAt.map(SQLiteValue.integer) ?? .null,
        attempt.endedAt.map(SQLiteValue.integer) ?? .null,
        attempt.cancelHash.map(SQLiteValue.blob) ?? .null,
      ])
    return changes == 1
  }

  /// What this worker recorded of the job: its highest attempt here, and whether any attempt of it began
  /// executing here or has not ended and still may. None for a job id that names no content hash.
  func history(of jobID: String) throws -> JobHistory {
    guard let id = storedJobID(jobID) else { return .none }
    return try row(
      """
      SELECT coalesce(max(attempt), 0), coalesce(max(executing_at IS NOT NULL
        OR phase IN ('admitted', 'start_requested', 'told_started', 'executing')), 0)
      FROM attempts WHERE job_id = ?1
      """,
      [.blob(id)]
    ) { JobHistory(highestAttempt: try $0.integer(0), executed: try $0.integer(1) == 1) } ?? .none
  }

  func attempt(_ reference: AttemptReference) throws -> WorkerAttempt? {
    guard let id = storedJobID(reference.jobID) else { return nil }
    return try row(
      """
      SELECT job_id, attempt, spec, submitter, job_class, retry_safety, max_runtime_seconds, spec_expires_at,
        memory_bytes, cpu_millis, gpus, macos_vm_slots, phase, admitted_at, offer_expires_at, told_started_at,
        executing_at, ended_at, cancel_hash
      FROM attempts WHERE job_id = ?1 AND attempt = ?2
      """, [.blob(id), .integer(reference.attempt)], Self.workerAttempt)
  }

  /// Moves an attempt from `from` to `to`, stamping the time the move stands for. False, changing nothing, when
  /// the attempt is not in `from`; a move the phase table does not allow is an error.
  func move(_ reference: AttemptReference, from: AttemptPhase, to: AttemptPhase, at now: Int64) throws -> Bool
  {
    guard from.canMove(to: to) else { throw AttemptPhaseError.notAllowed(from: from, to: to) }
    guard let id = storedJobID(reference.jobID) else { return false }
    try run(
      """
      UPDATE attempts SET phase = ?3,
        told_started_at = CASE WHEN ?3 = 'told_started' THEN ?5 ELSE told_started_at END,
        executing_at = CASE WHEN ?3 = 'executing' THEN ?5 ELSE executing_at END,
        ended_at = CASE WHEN ?3 IN ('finished', 'refusing', 'dropped', 'fenced') THEN ?5 ELSE ended_at END
      WHERE job_id = ?1 AND attempt = ?2 AND phase = ?4
      """, .blob(id), .integer(reference.attempt), .text(to.rawValue), .text(from.rawValue), .integer(now))
    return changes == 1
  }

  /// What the attempts not yet ended hold, summed.
  func heldResources() throws -> Resources {
    try row(
      """
      SELECT coalesce(sum(memory_bytes), 0), coalesce(sum(cpu_millis), 0), coalesce(sum(gpus), 0),
        coalesce(sum(macos_vm_slots), 0)
      FROM attempts WHERE phase IN ('admitted', 'start_requested', 'told_started', 'executing')
      """
    ) {
      Resources(
        memoryBytes: try $0.integer(0), cpuMillis: try $0.integer(1), gpus: try $0.integer(2),
        macosVMSlots: try $0.integer(3))
    } ?? Resources(memoryBytes: 0, cpuMillis: 0, gpus: 0, macosVMSlots: 0)
  }

  static func workerAttempt(_ row: Row) throws -> WorkerAttempt {
    WorkerAttempt(
      reference: AttemptReference(jobID: try row.blob(0).lowercaseHex, attempt: try row.integer(1)),
      spec: try row.blob(2), submitter: try row.text(3), jobClass: try row.text(4),
      retrySafety: try decoded(try row.text(5)), maxRuntimeSeconds: try row.integer(6),
      specExpiresAt: try row.integer(7),
      resources: Resources(
        memoryBytes: try row.integer(8), cpuMillis: try row.integer(9), gpus: try row.integer(10),
        macosVMSlots: try row.integer(11)),
      phase: try decoded(try row.text(12)), admittedAt: try row.integer(13),
      offerExpiresAt: try row.integer(14),
      toldStartedAt: try row.optionalInteger(15), executingAt: try row.optionalInteger(16),
      endedAt: try row.optionalInteger(17), cancelHash: try row.optionalBlob(18))
  }

  // MARK: Outbox

  /// Queues a result for delivery. False, changing nothing, when one is already queued for the attempt: the
  /// first result stands. Inserted only when none is, rather than with `ON CONFLICT DO NOTHING`: the outbox's
  /// replace guard refuses an insert that conflicts with a row, whatever the conflict clause.
  func enqueue(_ entry: OutboxEntry) throws -> Bool {
    try run(
      """
      INSERT INTO outbox (job_id, attempt, outcome, exit_code, reason, object, queued_at)
      SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7
      WHERE NOT EXISTS (SELECT 1 FROM outbox WHERE job_id = ?1 AND attempt = ?2)
      """, .text(entry.reference.jobID), .integer(entry.reference.attempt), .text(entry.outcome.rawValue),
      entry.exitCode.map(SQLiteValue.integer) ?? .null, entry.reason.map(SQLiteValue.text) ?? .null,
      .blob(entry.object), .integer(entry.queuedAt))
    return changes == 1
  }

  /// Results not yet answered, oldest first.
  func pendingResults() throws -> [OutboxEntry] {
    try rows(
      """
      SELECT job_id, attempt, outcome, exit_code, reason, object, queued_at FROM outbox
      WHERE answered_at IS NULL ORDER BY queued_at, job_id, attempt
      """
    ) { row in
      OutboxEntry(
        reference: AttemptReference(jobID: try row.text(0), attempt: try row.integer(1)),
        outcome: try decoded(try row.text(2)), exitCode: try row.optionalInteger(3),
        reason: try row.optionalText(4), object: try row.blob(5), queuedAt: try row.integer(6))
    }
  }

  /// Whether a result for the attempt was ever queued, answered or not.
  func hasResult(for reference: AttemptReference) throws -> Bool {
    try row(
      "SELECT 1 FROM outbox WHERE job_id = ?1 AND attempt = ?2",
      [.text(reference.jobID), .integer(reference.attempt)]
    ) { _ in true } ?? false
  }

  /// Replaces an unanswered result's signed bytes with a newly signed copy of the same result.
  func replaceResultObject(of reference: AttemptReference, with object: Data) throws {
    try run(
      "UPDATE outbox SET object = ?3 WHERE job_id = ?1 AND attempt = ?2 AND answered_at IS NULL",
      .text(reference.jobID), .integer(reference.attempt), .blob(object))
  }

  /// Records the coordinator's answer to a result: `accepted`, or the reason it gave for not taking it.
  func markAnswered(_ reference: AttemptReference, answer: String, at now: Int64) throws {
    try run(
      "UPDATE outbox SET answered_at = ?3, answer = ?4 WHERE job_id = ?1 AND attempt = ?2 AND answered_at IS NULL",
      .text(reference.jobID), .integer(reference.attempt), .integer(now), .text(answer))
  }

  /// Deletes results answered before `time`.
  func pruneAnswered(before time: Int64) throws {
    try run("DELETE FROM outbox WHERE answered_at IS NOT NULL AND answered_at < ?1", .integer(time))
  }

  // MARK: Events

  func appendEvent(
    at now: Int64, _ event: WorkerEventKind, reference: AttemptReference? = nil, reason: String
  ) throws {
    try run(
      "INSERT INTO worker_events (at, job_id, attempt, event, reason) VALUES (?1, ?2, ?3, ?4, ?5)",
      .integer(now), reference.map { SQLiteValue.text($0.jobID) } ?? .null,
      reference.map { SQLiteValue.integer($0.attempt) } ?? .null, .text(event.rawValue), .text(reason))
  }

  /// How many events of `kind` were recorded after `time`.
  func eventCount(_ kind: WorkerEventKind, after time: Int64) throws -> Int64 {
    try row(
      "SELECT count(*) FROM worker_events WHERE event = ?1 AND at > ?2",
      [.text(kind.rawValue), .integer(time)]
    ) { try $0.integer(0) } ?? 0
  }

  /// The event log, oldest first.
  func events() throws -> [WorkerEvent] {
    try rows("SELECT at, job_id, attempt, event, reason FROM worker_events ORDER BY sequence") { row in
      let reference = try row.optionalText(1).map { jobID in
        AttemptReference(jobID: jobID, attempt: try row.integer(2))
      }
      return WorkerEvent(
        at: try row.integer(0), reference: reference, event: try decoded(try row.text(3)),
        reason: try row.text(4))
    }
  }
}

extension Connection {
  /// The attempts a heartbeat lists, oldest first: asked to start, started, or ended with the result unanswered.
  /// Listing an offer asks to start it, so an attempt never told `started` and told to stop is not listed.
  func listedAttempts() throws -> [AttemptReference] {
    try rows(
      """
      SELECT job_id, attempt FROM attempts
      WHERE phase IN ('start_requested', 'told_started', 'executing', 'finished')
      ORDER BY admitted_at, job_id, attempt
      """
    ) { AttemptReference(jobID: try $0.blob(0).lowercaseHex, attempt: try $0.integer(1)) }
  }
}

extension Connection {
  /// The attempts not yet ended that this worker still acts on: admitted, asked to start, told started or running.
  func liveAttempts() throws -> [WorkerAttempt] {
    try rows(
      """
      SELECT job_id, attempt, spec, submitter, job_class, retry_safety, max_runtime_seconds, spec_expires_at,
        memory_bytes, cpu_millis, gpus, macos_vm_slots, phase, admitted_at, offer_expires_at, told_started_at,
        executing_at, ended_at, cancel_hash
      FROM attempts WHERE phase IN ('admitted', 'start_requested', 'told_started', 'executing')
      ORDER BY admitted_at, job_id, attempt
      """, [], Self.workerAttempt)
  }

  /// Keeps the content hash of the cancel obeyed for this attempt, and for no other.
  func keepCancel(_ contentHash: Data, for reference: AttemptReference) throws {
    guard let id = storedJobID(reference.jobID) else { throw CorruptRow() }
    try run(
      "UPDATE attempts SET cancel_hash = ?3 WHERE job_id = ?1 AND attempt = ?2 AND cancel_hash IS NULL",
      .blob(id), .integer(reference.attempt), .blob(contentHash))
  }
}
