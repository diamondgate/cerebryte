import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// The job specs this client signed and submitted, each by its job id, the spec's content hash. A result is judged
/// against the spec the client signed (``ResultCheck``): who its payload was sealed to and what it asked for, which
/// the coordinator's record of the job only claims. The spec is recorded before it is sent, so one whose submission
/// went unanswered is recorded too. A record is pruned once its job can no longer run and the retention has passed
/// since it was recorded; a job without one reads `job_spec_not_held`, as one submitted elsewhere does.
public struct SubmittedJobs: Sendable {
  /// Records looked at per prune, the oldest first, so pruning never makes one submit slow.
  public static let pruneBatch = 256

  /// How long past its spec's expiry, by this client's clock as it prunes, a worker may still begin a job: the 120 s
  /// clock tolerance past which a worker never begins one (docs/spec/worker.md, "Running an attempt"); 240 s more by
  /// the coordinator's clock, for a worker whose clock is that far behind it as its heartbeat is still taken
  /// (docs/spec/job-queue.md, "Fencing"); and 120 s more for this client's clock, which is at most that far ahead of
  /// the coordinator's: the caller prunes only in a session it has opened, and the coordinator refuses a session
  /// hello issued further ahead (`not_yet_valid`).
  static let latestStartPastExpiry: Int64 = 480
  /// The coordinator's default runtime grace (docs/spec/job-queue.md, "Runtime deadline"), as a margin: the worker
  /// itself stops a run at its maximum runtime.
  static let runtimeGrace: Int64 = 300

  private let database: Database

  public init(database: Database) { self.database = database }

  /// Records `job`'s spec; recording it again keeps the first, which holds the same bytes.
  public func record(_ job: SealedJob, at now: Int64) throws(SubmittedJobsUnavailable) {
    try stored { connection in
      try connection.run(
        """
        INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, ?2, ?3)
        ON CONFLICT (job_id) DO NOTHING
        """, .text(job.jobID), .blob(job.signed), .integer(now))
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

  /// Removes, in one transaction, the records among the oldest ``pruneBatch`` recorded more than `retention` seconds
  /// before `now` whose jobs can no longer run at `now`; answers how many it removed. A record whose spec does not
  /// parse is kept, since nothing shows that its job has ended. `now` must be read while a session the coordinator
  /// accepted is open, which bounds this client's clock (``latestStartPastExpiry``).
  public func prune(at now: Int64, retainingFor retention: Int64) throws(SubmittedJobsUnavailable) -> Int {
    let (recordedBefore, overflow) = now.subtractingReportingOverflow(retention)
    guard !overflow else { return 0 }
    return try stored { connection in
      try connection.transaction {
        let candidates = try connection.rows(
          """
          SELECT job_id, job_spec FROM submitted_jobs WHERE recorded_at < ?1
          ORDER BY recorded_at, job_id LIMIT ?2
          """, [.integer(recordedBefore), .integer(Int64(Self.pruneBatch))]
        ) { (id: try $0.text(0), spec: try $0.blob(1)) }
        var pruned = 0
        for candidate in candidates where Self.canNoLongerRun(candidate.spec, at: now) {
          try connection.run("DELETE FROM submitted_jobs WHERE job_id = ?1", .text(candidate.id))
          pruned += 1
        }
        return pruned
      }
    }
  }

  /// Whether the job of `spec` can no longer run at `now`: no worker begins it later than
  /// ``latestStartPastExpiry`` past its expiry, nor runs it longer than its maximum runtime, plus the
  /// ``runtimeGrace``. A time past the end of the integers is never reached.
  static func canNoLongerRun(_ spec: Data, at now: Int64) -> Bool {
    guard let object = try? SignedObject(parsing: spec),
      let body = try? StrictJSONBody.decode(JobSpecBody.self, from: object.body)
    else { return false }
    var lastRunning = object.header.expiresAt
    for addend in [latestStartPastExpiry, body.schedule.maxRuntimeSeconds, runtimeGrace] {
      let (sum, overflow) = lastRunning.addingReportingOverflow(addend)
      guard !overflow else { return false }
      lastRunning = sum
    }
    return now > lastRunning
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
