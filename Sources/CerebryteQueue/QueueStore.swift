import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

// The queue's SQL. Every function runs on a connection the caller holds, usually inside a transaction.

struct JobRow: Equatable, Sendable {
  let id: Data
  let submitter: String
  let uniqueID: Data
  let spec: Data
  let schedule: ValidSchedule
  let issuedAt: Int64
  let expiresAt: Int64
  let submittedAt: Int64
  var notBefore: Int64
  var state: JobState
  var stateReason: TransitionReason
  var infrastructureRetries: Int64
  var cancelObject: Data?
  /// Version of the coordinator's roster when it accepted the job.
  let rosterVersion: UInt64
}

struct AttemptRow: Equatable, Sendable {
  let jobID: Data
  let number: Int64
  let nodeID: String
  let claimUniqueID: Data
  var state: AttemptState
  let offeredAt: Int64
  let offerExpiresAt: Int64
  var startedAt: Int64?
  var endedAt: Int64?
  var endReason: TransitionReason?
  var resultObject: Data?
}

enum Liveness: String, Sendable, Comparable {
  case alive, suspect, lost

  private var rank: Int {
    switch self {
    case .alive: 0
    case .suspect: 1
    case .lost: 2
    }
  }

  static func < (lhs: Liveness, rhs: Liveness) -> Bool { lhs.rank < rhs.rank }
}

struct NodeRow: Equatable, Sendable {
  let nodeID: String
  var lastHeartbeatIssuedAt: Int64
  var lastHeartbeatReceivedAt: Int64
  var capacity: Capacity
  var liveness: Liveness
}

/// A value read from the database that the schema should have made impossible.
struct CorruptRow: Error {}

private func decoded<Value: RawRepresentable>(_ raw: String) throws -> Value where Value.RawValue == String {
  guard let value = Value(rawValue: raw) else { throw CorruptRow() }
  return value
}

private func encodedLabels(_ labels: [String]) throws -> String {
  String(decoding: try JSONEncoder().encode(labels), as: UTF8.self)
}

extension Connection {
  // MARK: Jobs

  func insertJob(_ job: JobRow) throws {
    let schedule = job.schedule
    try run(
      """
      INSERT INTO jobs (job_id, submitter, unique_id, spec, job_class, band, node_labels, memory_bytes,
        cpu_millis, gpus, macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at,
        submitted_at, not_before, state, state_reason, infrastructure_retries, cancel_object, roster_version)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22)
      """,
      .blob(job.id), .text(job.submitter), .blob(job.uniqueID), .blob(job.spec), .text(schedule.jobClass),
      .text(schedule.band.rawValue), .text(try encodedLabels(schedule.nodeLabels)),
      .integer(schedule.resources.memoryBytes), .integer(schedule.resources.cpuMillis),
      .integer(schedule.resources.gpus), .integer(schedule.resources.macosVMSlots),
      .text(schedule.retrySafety.rawValue), .integer(schedule.maxRuntimeSeconds), .integer(job.issuedAt),
      .integer(job.expiresAt), .integer(job.submittedAt), .integer(job.notBefore), .text(job.state.rawValue),
      .text(job.stateReason.rawValue), .integer(job.infrastructureRetries),
      job.cancelObject.map { .blob($0) } ?? .null, .integer(Int64(clamping: job.rosterVersion)))
  }

  /// Writes the job's mutable columns.
  func updateJob(_ job: JobRow) throws {
    try run(
      """
      UPDATE jobs SET not_before = ?2, state = ?3, state_reason = ?4, infrastructure_retries = ?5,
        cancel_object = ?6
      WHERE job_id = ?1
      """,
      .blob(job.id), .integer(job.notBefore), .text(job.state.rawValue), .text(job.stateReason.rawValue),
      .integer(job.infrastructureRetries), job.cancelObject.map { .blob($0) } ?? .null)
  }

  func job(_ id: Data) throws -> JobRow? {
    try row(
      """
      SELECT job_id, submitter, unique_id, spec, job_class, band, node_labels, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at, submitted_at, not_before, state,
        state_reason, infrastructure_retries, cancel_object, roster_version
      FROM jobs WHERE job_id = ?1
      """, [.blob(id)], jobRow)
  }

  func job(submitter: String, uniqueID: Data) throws -> JobRow? {
    try row(
      """
      SELECT job_id, submitter, unique_id, spec, job_class, band, node_labels, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at, submitted_at, not_before, state,
        state_reason, infrastructure_retries, cancel_object, roster_version
      FROM jobs WHERE submitter = ?1 AND unique_id = ?2
      """, [.text(submitter), .blob(uniqueID)], jobRow)
  }

  /// Queued jobs whose back-off has ended.
  func dispatchableJobs(at now: Int64) throws -> [JobRow] {
    try rows(
      """
      SELECT job_id, submitter, unique_id, spec, job_class, band, node_labels, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at, submitted_at, not_before, state,
        state_reason, infrastructure_retries, cancel_object, roster_version
      FROM jobs WHERE state = 'queued' AND not_before <= ?1
      """, [.integer(now)], jobRow)
  }

  /// Queued or offered jobs past their spec's expiry.
  func expiredJobs(at now: Int64) throws -> [JobRow] {
    try rows(
      """
      SELECT job_id, submitter, unique_id, spec, job_class, band, node_labels, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at, submitted_at, not_before, state,
        state_reason, infrastructure_retries, cancel_object, roster_version
      FROM jobs WHERE state IN ('queued', 'assigned') AND expires_at < ?1
      """, [.integer(now)], jobRow)
  }

  /// One page of a submitter's jobs after the cursor position, in submission order.
  func jobs(
    submitter: String, state: JobState?, band: Band?, after position: (submittedAt: Int64, jobID: Data),
    limit: Int
  ) throws -> [JobRow] {
    try rows(
      """
      SELECT job_id, submitter, unique_id, spec, job_class, band, node_labels, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, retry_safety, max_runtime_seconds, issued_at, expires_at, submitted_at, not_before, state,
        state_reason, infrastructure_retries, cancel_object, roster_version
      FROM jobs
      WHERE submitter = ?1 AND (?2 IS NULL OR state = ?2) AND (?3 IS NULL OR band = ?3)
        AND (submitted_at > ?4 OR (submitted_at = ?4 AND job_id > ?5))
      ORDER BY submitted_at, job_id LIMIT ?6
      """,
      [
        .text(submitter), state.map { .text($0.rawValue) } ?? .null, band.map { .text($0.rawValue) } ?? .null,
        .integer(position.submittedAt), .blob(position.jobID), .integer(Int64(limit)),
      ], jobRow)
  }

  func queuedJobCount(submitter: String) throws -> Int64 {
    try row("SELECT count(*) FROM jobs WHERE submitter = ?1 AND state = 'queued'", [.text(submitter)]) {
      try $0.integer(0)
    } ?? 0
  }

  private func jobRow(_ row: Row) throws -> JobRow {
    let labels = try JSONDecoder().decode([String].self, from: Data(try row.text(6).utf8))
    let schedule = ValidSchedule(
      jobClass: try row.text(4), band: try decoded(try row.text(5)), nodeLabels: labels,
      resources: Resources(
        memoryBytes: try row.integer(7), cpuMillis: try row.integer(8), gpus: try row.integer(9),
        macosVMSlots: try row.integer(10)),
      retrySafety: try decoded(try row.text(11)), maxRuntimeSeconds: try row.integer(12))
    return JobRow(
      id: try row.blob(0), submitter: try row.text(1), uniqueID: try row.blob(2), spec: try row.blob(3),
      schedule: schedule, issuedAt: try row.integer(13), expiresAt: try row.integer(14),
      submittedAt: try row.integer(15), notBefore: try row.integer(16), state: try decoded(try row.text(17)),
      stateReason: try decoded(try row.text(18)), infrastructureRetries: try row.integer(19),
      cancelObject: try row.optionalBlob(20), rosterVersion: UInt64(clamping: try row.integer(21)))
  }

  // MARK: Events and refusals

  func appendEvent(
    job: Data, at now: Int64, from: JobState?, to: JobState, attempt: Int64?, node: String?,
    reason: TransitionReason
  ) throws {
    try run(
      """
      INSERT INTO job_events (job_id, sequence, at, from_state, to_state, attempt, node_id, reason)
      VALUES (?1, (SELECT coalesce(max(sequence), 0) + 1 FROM job_events WHERE job_id = ?1), ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      .blob(job), .integer(now), from.map { .text($0.rawValue) } ?? .null, .text(to.rawValue),
      attempt.map { .integer($0) } ?? .null, node.map { .text($0) } ?? .null, .text(reason.rawValue))
  }

  func events(of job: Data) throws -> [JobHistoryEntry] {
    try rows(
      """
      SELECT sequence, at, from_state, to_state, attempt, node_id, reason
      FROM job_events WHERE job_id = ?1 ORDER BY sequence
      """, [.blob(job)]
    ) { row in
      JobHistoryEntry(
        sequence: try row.integer(0), at: try row.integer(1),
        fromState: try row.optionalText(2).map { raw throws in try decoded(raw) },
        toState: try decoded(try row.text(3)),
        attempt: try row.optionalInteger(4), nodeID: try row.optionalText(5),
        reason: try decoded(try row.text(6)))
    }
  }

  func recordRefusal(job: Data, node: String, at now: Int64) throws {
    try run(
      "INSERT OR IGNORE INTO job_refusals (job_id, node_id, refused_at) VALUES (?1, ?2, ?3)", .blob(job),
      .text(node), .integer(now))
  }

  /// Jobs never to be offered to `node` again: those it refused, those whose offers it let lapse
  /// `abandonedThreshold` times, and those whose offers it refused for its clock `clockRefusedThreshold` times.
  func jobsExcluded(for node: String, abandonedThreshold: Int64, clockRefusedThreshold: Int64) throws -> Set<
    Data
  > {
    Set(
      try rows(
        """
        SELECT job_id FROM job_refusals WHERE node_id = ?1
        UNION
        SELECT job_id FROM attempts
        WHERE node_id = ?1 AND state = 'abandoned'
          AND end_reason NOT IN ('start_not_permitted', 'clock_refused', 'clock_offset')
        GROUP BY job_id HAVING count(*) >= ?2
        UNION
        SELECT job_id FROM attempts
        WHERE node_id = ?1 AND state = 'abandoned' AND end_reason = 'clock_refused'
        GROUP BY job_id HAVING count(*) >= ?3
        """, [.text(node), .integer(abandonedThreshold), .integer(clockRefusedThreshold)]
      ) { try $0.blob(0) })
  }

  /// Whether the node was ever told `started` for the attempt: by an acknowledged start, or a heartbeat reply.
  func wasToldStarted(job: Data, attempt: Int64) throws -> Bool {
    try row(
      """
      SELECT 1 FROM job_events
      WHERE job_id = ?1 AND attempt = ?2 AND reason IN ('started', 'started_by_heartbeat') LIMIT 1
      """, [.blob(job), .integer(attempt)]
    ) { _ in true } ?? false
  }

  /// Whether the job's history already holds this fence.
  func hasEvent(job: Data, attempt: Int64, reason: TransitionReason) throws -> Bool {
    try row(
      "SELECT 1 FROM job_events WHERE job_id = ?1 AND attempt = ?2 AND reason = ?3 LIMIT 1",
      [.blob(job), .integer(attempt), .text(reason.rawValue)]
    ) { _ in true } ?? false
  }

  /// Logs a node event: a stop for an attempt that is not the node's own, or the protocol violation of running
  /// an attempt never acknowledged. Once per (node, job, attempt, reason); true if this call logged it.
  @discardableResult
  func recordNodeEvent(
    node: String, job: Data, attempt: Int64, reason: TransitionReason, at now: Int64
  ) throws -> Bool {
    // Not `INSERT OR IGNORE`: the log's replace guard refuses a repeat before any conflict clause applies.
    try run(
      """
      INSERT INTO node_events (node_id, job_id, attempt, reason, at) SELECT ?1, ?2, ?3, ?4, ?5
      WHERE NOT EXISTS (
        SELECT 1 FROM node_events WHERE node_id = ?1 AND job_id = ?2 AND attempt = ?3 AND reason = ?4)
      """, .text(node), .blob(job), .integer(attempt), .text(reason.rawValue), .integer(now))
    return changes > 0
  }

  /// Logs a signed object accepted under the development key.
  func recordDevelopmentKeyAcceptance(
    signer: String, uniqueID: Data, objectType: ObjectType, at now: Int64
  ) throws {
    try run(
      """
      INSERT INTO development_key_acceptances (signer, unique_id, object_type, at) VALUES (?1, ?2, ?3, ?4)
      """, .text(signer), .blob(uniqueID), .text(objectType.name), .integer(now))
  }

  /// Deletes development-key acceptances past their 14 days, by SQLite's clock as the schema requires.
  func pruneDevelopmentKeyAcceptances() throws {
    try run(
      """
      DELETE FROM development_key_acceptances WHERE at < CAST(strftime('%s', 'now') AS INTEGER) - 1209600
      """)
  }

  // MARK: Attempts

  func insertAttempt(_ attempt: AttemptRow) throws {
    try run(
      """
      INSERT INTO attempts (job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      .blob(attempt.jobID), .integer(attempt.number), .text(attempt.nodeID), .blob(attempt.claimUniqueID),
      .text(attempt.state.rawValue), .integer(attempt.offeredAt), .integer(attempt.offerExpiresAt))
  }

  func updateAttempt(_ attempt: AttemptRow) throws {
    try run(
      """
      UPDATE attempts SET state = ?3, started_at = ?4, ended_at = ?5, end_reason = ?6, result_object = ?7
      WHERE job_id = ?1 AND number = ?2
      """,
      .blob(attempt.jobID), .integer(attempt.number), .text(attempt.state.rawValue),
      attempt.startedAt.map { .integer($0) } ?? .null, attempt.endedAt.map { .integer($0) } ?? .null,
      attempt.endReason.map { .text($0.rawValue) } ?? .null, attempt.resultObject.map { .blob($0) } ?? .null)
  }

  func attempt(job: Data, number: Int64) throws -> AttemptRow? {
    try row(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE job_id = ?1 AND number = ?2
      """, [.blob(job), .integer(number)], attemptRow)
  }

  func attempt(node: String, claimUniqueID: Data) throws -> AttemptRow? {
    try row(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE node_id = ?1 AND claim_unique_id = ?2
      """, [.text(node), .blob(claimUniqueID)], attemptRow)
  }

  func attempts(of job: Data) throws -> [AttemptRow] {
    try rows(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE job_id = ?1 ORDER BY number
      """, [.blob(job)], attemptRow)
  }

  func liveAttempt(of job: Data) throws -> AttemptRow? {
    try row(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE job_id = ?1 AND state IN ('offered', 'running')
      """, [.blob(job)], attemptRow)
  }

  func liveAttempts(on node: String) throws -> [AttemptRow] {
    try rows(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE node_id = ?1 AND state IN ('offered', 'running')
      """, [.text(node)], attemptRow)
  }

  /// Offers of side-effects jobs on `node` that its next heartbeat settles: lapsed, or with a cancel or the
  /// spec's expiry pending.
  func heldOffers(on node: String, at now: Int64) throws -> [AttemptRow] {
    try rows(
      """
      SELECT a.job_id, a.number, a.node_id, a.claim_unique_id, a.state, a.offered_at, a.offer_expires_at,
        a.started_at, a.ended_at, a.end_reason, a.result_object
      FROM attempts a JOIN jobs j ON j.job_id = a.job_id
      WHERE a.node_id = ?1 AND a.state = 'offered' AND j.retry_safety = 'side_effects'
        AND (a.offer_expires_at < ?2 OR j.state = 'cancel_requested' OR j.expires_at < ?2)
      """, [.text(node), .integer(now)], attemptRow)
  }

  /// Running attempts past their job's `max_runtime_seconds` plus `grace`, each deadline pushed out by the seconds
  /// the coordinator refused work while it ran.
  func overdueAttempts(grace: Int64, at now: Int64) throws -> [AttemptRow] {
    try rows(
      """
      SELECT a.job_id, a.number, a.node_id, a.claim_unique_id, a.state, a.offered_at, a.offer_expires_at,
        a.started_at, a.ended_at, a.end_reason, a.result_object
      FROM attempts a JOIN jobs j ON j.job_id = a.job_id
      WHERE a.state = 'running' AND a.started_at + j.max_runtime_seconds + a.refused_seconds + ?1 < ?2
      """, [.integer(grace), .integer(now)], attemptRow)
  }

  /// When the sweep is expected to have settled each running attempt of `job`, by attempt number: `sweepInterval`
  /// past the bound of ``overdueAttempts(grace:at:)``, whose sum this repeats. A sum past the end of the integers is
  /// cast to the last of them.
  func settlementTimes(of job: Data, grace: Int64, sweepInterval: Int64) throws -> [Int64: Int64] {
    Dictionary(
      uniqueKeysWithValues: try rows(
        """
        SELECT a.number, CAST(a.started_at + j.max_runtime_seconds + a.refused_seconds + ?2 + ?3 AS INTEGER)
        FROM attempts a JOIN jobs j ON j.job_id = a.job_id
        WHERE a.job_id = ?1 AND a.state = 'running'
        """, [.blob(job), .integer(grace), .integer(sweepInterval)]
      ) { (try $0.integer(0), try $0.integer(1)) })
  }

  /// Pushes out by `seconds` the offer timeout of every standing offer made before `resumed`, and the runtime
  /// deadline of every running attempt started before it.
  func extendLiveAttempts(by seconds: Int64, before resumed: Int64) throws {
    try run(
      "UPDATE attempts SET offer_expires_at = offer_expires_at + ?1 WHERE state = 'offered' AND offered_at < ?2",
      .integer(seconds), .integer(resumed))
    try run(
      "UPDATE attempts SET refused_seconds = refused_seconds + ?1 WHERE state = 'running' AND started_at < ?2",
      .integer(seconds), .integer(resumed))
  }

  func expiredOffers(at now: Int64) throws -> [AttemptRow] {
    try rows(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE state = 'offered' AND offer_expires_at < ?1
      """, [.integer(now)], attemptRow)
  }

  /// Resources held by the live attempts on a node.
  func resourcesInUse(on node: String) throws -> Resources {
    try row(
      """
      SELECT coalesce(sum(j.memory_bytes), 0), coalesce(sum(j.cpu_millis), 0), coalesce(sum(j.gpus), 0),
        coalesce(sum(j.macos_vm_slots), 0)
      FROM attempts a JOIN jobs j ON j.job_id = a.job_id
      WHERE a.node_id = ?1 AND a.state IN ('offered', 'running')
      """, [.text(node)]
    ) { row in
      Resources(
        memoryBytes: try row.integer(0), cpuMillis: try row.integer(1), gpus: try row.integer(2),
        macosVMSlots: try row.integer(3))
    } ?? Resources(memoryBytes: 0, cpuMillis: 0, gpus: 0, macosVMSlots: 0)
  }

  /// Live attempts per submitter, for the per-identity running limit.
  func liveAttemptCounts() throws -> [String: Int] {
    Dictionary(
      uniqueKeysWithValues: try rows(
        """
        SELECT j.submitter, count(*) FROM attempts a JOIN jobs j ON j.job_id = a.job_id
        WHERE a.state IN ('offered', 'running') GROUP BY j.submitter
        """
      ) { row in (try row.text(0), Int(try row.integer(1))) })
  }

  /// Every offer the node holds unstarted.
  func offers(on node: String) throws -> [AttemptRow] {
    try rows(
      """
      SELECT job_id, number, node_id, claim_unique_id, state, offered_at, offer_expires_at, started_at, ended_at,
        end_reason, result_object
      FROM attempts WHERE node_id = ?1 AND state = 'offered'
      """, [.text(node)], attemptRow)
  }

  /// Offers the node holds that it has not started.
  func unstartedOffers(on node: String) throws -> Int64 {
    try row("SELECT count(*) FROM attempts WHERE node_id = ?1 AND state = 'offered'", [.text(node)]) {
      try $0.integer(0)
    } ?? 0
  }

  func nextAttemptNumber(of job: Data) throws -> Int64 {
    try row("SELECT coalesce(max(number), 0) + 1 FROM attempts WHERE job_id = ?1", [.blob(job)]) {
      try $0.integer(0)
    } ?? 1
  }

  private func attemptRow(_ row: Row) throws -> AttemptRow {
    AttemptRow(
      jobID: try row.blob(0), number: try row.integer(1), nodeID: try row.text(2),
      claimUniqueID: try row.blob(3),
      state: try decoded(try row.text(4)), offeredAt: try row.integer(5), offerExpiresAt: try row.integer(6),
      startedAt: try row.optionalInteger(7), endedAt: try row.optionalInteger(8),
      endReason: try row.optionalText(9).map { raw throws in try decoded(raw) },
      resultObject: try row.optionalBlob(10))
  }

  // MARK: Nodes

  func node(_ id: String) throws -> NodeRow? {
    try row(
      """
      SELECT node_id, last_heartbeat_issued_at, last_heartbeat_received_at, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, liveness
      FROM nodes WHERE node_id = ?1
      """, [.text(id)], nodeRow)
  }

  func nodes() throws -> [NodeRow] {
    try rows(
      """
      SELECT node_id, last_heartbeat_issued_at, last_heartbeat_received_at, memory_bytes, cpu_millis, gpus,
        macos_vm_slots, liveness
      FROM nodes ORDER BY node_id
      """, [], nodeRow)
  }

  /// Records that `node` was heard from at `now`, and nothing else of it.
  func heard(from node: String, at now: Int64) throws {
    try run("UPDATE nodes SET last_heartbeat_received_at = ?2 WHERE node_id = ?1", .text(node), .integer(now))
  }

  func saveNode(_ node: NodeRow) throws {
    try run(
      """
      INSERT INTO nodes (node_id, last_heartbeat_issued_at, last_heartbeat_received_at, memory_bytes, cpu_millis,
        gpus, macos_vm_slots, liveness)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
      ON CONFLICT (node_id) DO UPDATE SET last_heartbeat_issued_at = excluded.last_heartbeat_issued_at,
        last_heartbeat_received_at = excluded.last_heartbeat_received_at, memory_bytes = excluded.memory_bytes,
        cpu_millis = excluded.cpu_millis, gpus = excluded.gpus, macos_vm_slots = excluded.macos_vm_slots,
        liveness = excluded.liveness
      """,
      .text(node.nodeID), .integer(node.lastHeartbeatIssuedAt), .integer(node.lastHeartbeatReceivedAt),
      .integer(node.capacity.memoryBytes), .integer(node.capacity.cpuMillis), .integer(node.capacity.gpus),
      .integer(node.capacity.macosVMSlots), .text(node.liveness.rawValue))
  }

  private func nodeRow(_ row: Row) throws -> NodeRow {
    NodeRow(
      nodeID: try row.text(0), lastHeartbeatIssuedAt: try row.integer(1),
      lastHeartbeatReceivedAt: try row.integer(2),
      capacity: Capacity(
        memoryBytes: try row.integer(3), cpuMillis: try row.integer(4), gpus: try row.integer(5),
        macosVMSlots: try row.integer(6)),
      liveness: try decoded(try row.text(7)))
  }

  // MARK: Scheduling tuning

  /// Appends `tuning` as the new chain head.
  func appendTuning(
    _ tuning: AppliedTuning, previousHash: Data?, uniqueID: Data, rosterVersion: UInt64
  ) throws {
    try run(
      """
      INSERT INTO scheduling_tunings
        (content_hash, previous_hash, signer, unique_id, roster_version, object, applied_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      .blob(tuning.contentHash), previousHash.map { .blob($0) } ?? .null, .text(tuning.signer),
      .blob(uniqueID),
      .integer(Int64(clamping: rosterVersion)), .blob(tuning.object), .integer(tuning.appliedAt))
  }

  /// The chain head, with the settings its object sets.
  func currentTuning() throws -> (applied: AppliedTuning, settings: SchedulingSettings)? {
    try row(
      "SELECT content_hash, signer, applied_at, object FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1"
    ) { row in
      let applied = AppliedTuning(
        contentHash: try row.blob(0), signer: try row.text(1), appliedAt: try row.integer(2),
        object: try row.blob(3))
      let body = try JSONDecoder().decode(
        SchedulingTuningBody.self, from: try SignedObject(parsing: applied.object).body)
      return (applied, body.settings)
    }
  }

  /// Records the settings in force and the roster's bounds they were computed under; nil bounds: the roster
  /// has no scheduling object.
  func appendPolicyEvent(
    _ reason: PolicyEventReason, setting change: (name: String, from: String, to: String)? = nil,
    rosterVersion: UInt64, tuningHash: Data?, effective: SchedulingSettings, bounds: SchedulingBounds?,
    at now: Int64
  ) throws {
    try run(
      """
      INSERT INTO scheduling_policy_events
        (at, reason, roster_version, tuning_hash, setting, old_value, new_value, effective, bounds)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
      """,
      .integer(now), .text(reason.rawValue), .integer(Int64(clamping: rosterVersion)),
      tuningHash.map { .blob($0) } ?? .null, change.map { .text($0.name) } ?? .null,
      change.map { .text($0.from) } ?? .null, change.map { .text($0.to) } ?? .null,
      .text(try Self.canonicalText(effective)), try bounds.map { .text(try Self.canonicalText($0)) } ?? .null)
  }

  /// The settings in force after the last policy event and the bounds they were computed under, if any.
  func lastPolicy() throws -> (effective: SchedulingSettings, bounds: SchedulingBounds?)? {
    try row("SELECT effective, bounds FROM scheduling_policy_events ORDER BY sequence DESC LIMIT 1") { row in
      let decoder = JSONDecoder()
      return (
        try decoder.decode(SchedulingSettings.self, from: Data(try row.text(0).utf8)),
        try row.optionalText(1).map { try decoder.decode(SchedulingBounds.self, from: Data($0.utf8)) }
      )
    }
  }

  private static func canonicalText(_ value: some Encodable) throws -> String {
    String(decoding: try canonical.encode(value), as: UTF8.self)
  }

  private static var canonical: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
  }
}
