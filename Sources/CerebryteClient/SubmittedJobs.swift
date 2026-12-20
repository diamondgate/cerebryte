import CerebryteStorage
import Foundation

/// The job specs this client signed and submitted, each by its job id, the spec's content hash. A result is judged
/// against the spec the client signed (``ResultCheck``): who its payload was sealed to and what it asked for, which
/// the coordinator's record of the job only claims. The spec is recorded before it is sent, so one whose submission
/// went unanswered is recorded too.
public struct SubmittedJobs: Sendable {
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
