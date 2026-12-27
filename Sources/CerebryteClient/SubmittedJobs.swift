import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// The job specs this client signed and submitted, each by its job id, the spec's content hash. A result is judged
/// against the spec the client signed (``ResultCheck``): who its payload was sealed to and what it asked for, which
/// the coordinator's record of the job only claims. The spec is recorded before it is sent, so one whose submission
/// went unanswered is recorded too, with the last second its job could still run. A record is pruned once that second
/// and the retention since it was recorded have both passed; a job without one reads `job_spec_not_held`, as one
/// submitted elsewhere does.
public struct SubmittedJobs: Sendable {
  /// Records removed per prune, the oldest first, and records filled in per prune, so pruning never makes one submit
  /// slow.
  public static let pruneBatch = 256

  /// How long past its spec's expiry, by this client's clock in a session it has opened, a worker may still begin a
  /// job: the 120 s clock tolerance past which a worker never begins one (docs/spec/worker.md, "Running an attempt");
  /// 240 s more by the coordinator's clock, for a worker whose clock is that far behind it as its heartbeat is still
  /// taken (docs/spec/job-queue.md, "Fencing"); and 120 s more for this client's clock, which is at most that far ahead
  /// of the coordinator's, which refuses a session hello issued further ahead (`not_yet_valid`).
  static let latestStartPastExpiry: Int64 = 480
  /// The coordinator's default runtime grace (docs/spec/job-queue.md, "Runtime deadline"), as a margin: the worker
  /// itself stops a run at its maximum runtime.
  public static let defaultRuntimeGrace: Int64 = 300

  private let database: Database

  public init(database: Database) { self.database = database }

  /// Records `job`'s spec with its last running second; recording it again keeps the first, which holds the same
  /// bytes.
  public func record(_ job: SealedJob, at now: Int64) throws(SubmittedJobsUnavailable) {
    let lastRunning = Self.lastRunningSecond(of: job.signed).map(SQLiteValue.integer) ?? .null
    try stored { connection in
      try connection.run(
        """
        INSERT INTO submitted_jobs (job_id, job_spec, recorded_at, runnable_until) VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT (job_id) DO NOTHING
        """, .text(job.jobID), .blob(job.signed), .integer(now), lastRunning)
    }
  }

  /// The spec recorded for `jobID`, exact bytes; nil when this client recorded none.
  public func spec(of jobID: String) throws(SubmittedJobsUnavailable) -> Data? {
    try stored { connection in
      try connection.row("SELECT job_spec FROM submitted_jobs WHERE job_id = ?1", [.text(jobID)]) {
        try $0.blob(0)
      }
    }
  }

  /// Removes, in one transaction, the oldest ``pruneBatch`` records whose jobs can no longer run at `now` and that
  /// were recorded more than `retention` seconds before it; answers how many it removed. Records that may not go yet,
  /// however many, hold none of the others up. First, in the same transaction, it fills in the last running second
  /// of the oldest ``pruneBatch`` records made before the client kept it. A record with none, as one whose spec does
  /// not parse, is never removed. `now` must be read while a session the coordinator accepted is open, which bounds
  /// this client's clock (``latestStartPastExpiry``).
  public func prune(at now: Int64, retainingFor retention: Int64) throws(SubmittedJobsUnavailable) -> Int {
    try stored { connection in
      try connection.transaction {
        try Self.fillIn(in: connection)
        let (recordedBefore, overflow) = now.subtractingReportingOverflow(retention)
        guard !overflow else { return 0 }
        try connection.run(
          """
          DELETE FROM submitted_jobs WHERE job_id IN (
            SELECT job_id FROM submitted_jobs WHERE recorded_at < ?1 AND runnable_until < ?2
            ORDER BY recorded_at, job_id LIMIT ?3)
          """, .integer(recordedBefore), .integer(now), .integer(Int64(Self.pruneBatch)))
        return connection.changes
      }
    }
  }

  /// Fills in the last running second of the oldest ``pruneBatch`` records still to be filled in, from their specs.
  private static func fillIn(in connection: Connection) throws {
    let unfilled = try connection.rows(
      """
      SELECT u.job_id, s.job_spec FROM submitted_jobs_unfilled AS u
      LEFT JOIN submitted_jobs AS s ON s.job_id = u.job_id
      ORDER BY s.recorded_at, u.job_id LIMIT ?1
      """, [.integer(Int64(pruneBatch))]
    ) { (id: try $0.text(0), spec: try $0.optionalBlob(1)) }
    for record in unfilled {
      if let lastRunning = record.spec.flatMap({ lastRunningSecond(of: $0) }) {
        try connection.run(
          "UPDATE submitted_jobs SET runnable_until = ?2 WHERE job_id = ?1", .text(record.id),
          .integer(lastRunning))
      }
      try connection.run("DELETE FROM submitted_jobs_unfilled WHERE job_id = ?1", .text(record.id))
    }
  }

  /// The last second the job of `spec` could still run: no worker begins it later than ``latestStartPastExpiry``
  /// past its expiry, nor runs it longer than its maximum runtime, plus `runtimeGrace`, how long past that the
  /// coordinator settles it. Nil, for never, when the spec does not parse or the sum is past the end of the integers.
  /// Pruning keeps a record until then by the ``defaultRuntimeGrace``: the spec has expired by then, so it cannot be
  /// replayed. `submit --wait` waits until then, and longer while the coordinator expects to settle the job later.
  public static func lastRunningSecond(of spec: Data, runtimeGrace: Int64 = defaultRuntimeGrace) -> Int64? {
    guard let object = try? SignedObject(parsing: spec),
      let body = try? StrictJSONBody.decode(JobSpecBody.self, from: object.body)
    else { return nil }
    var lastRunning = object.header.expiresAt
    for addend in [latestStartPastExpiry, body.schedule.maxRuntimeSeconds, runtimeGrace] {
      let (sum, overflow) = lastRunning.addingReportingOverflow(addend)
      guard !overflow else { return nil }
      lastRunning = sum
    }
    return lastRunning
  }

  private func stored<T: Sendable>(
    _ body: (Connection) throws -> T
  ) throws(SubmittedJobsUnavailable) -> T {
    do {
      return try database.withConnection(body)
    } catch {
      throw SubmittedJobsUnavailable(detail: String(describing: error))
    }
  }
}

/// The client's database could not record or read a submitted job.
public struct SubmittedJobsUnavailable: Error, Equatable, Sendable {
  public let detail: String
}
