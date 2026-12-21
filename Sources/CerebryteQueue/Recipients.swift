import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// One recipient a job's payload is sealed to, as its box's header names it.
struct JobRecipient: Equatable, Sendable {
  let node: String
  let prekeyID: UUID

  init(node: String, prekeyID: UUID) {
    self.node = node
    self.prekeyID = prekeyID
  }

  init(_ recipient: SealedBox.Recipient) {
    self.init(node: recipient.id, prekeyID: recipient.prekeyID)
  }
}

extension JobQueue {
  /// Counts the queued jobs none of whose recipients could be offered them under `roster`, and raises
  /// `job_without_recipient` once for each (docs/spec/job-queue.md, "Recipients").
  func raiseJobsWithoutRecipient(under roster: VerifiedRoster, at now: Int64) throws(QueueRejection) {
    let threshold = policy.abandonedOffersBeforeExclusion
    let (without, ended) = try read { connection in
      var without: Set<Data> = []
      var excluded: [String: Set<Data>] = [:]
      var eligibility: [String: NodeEligibility?] = [:]
      // Every queued job, one waiting out a retry's back-off too.
      for job in try connection.dispatchableJobs(at: .max) where job.expiresAt >= now {
        var placeable = false
        for node in try connection.recipients(of: job.id).map(\.node) {
          let excludedJobs =
            try excluded[node]
            ?? connection.jobsExcluded(
              for: node, abandonedThreshold: threshold, clockRefusedThreshold: clockRefusalsExclusionThreshold
            )
          excluded[node] = excludedJobs
          let rule = eligibility[node] ?? NodeEligibility(node, under: roster, at: now)
          eligibility[node] = rule
          if !excludedJobs.contains(job.id), rule?.allows(job) == true {
            placeable = true
            break
          }
        }
        if !placeable { without.insert(job.id) }
      }
      let ended = try jobsWithoutRecipientRaised.filter { try connection.job($0)?.state.isTerminal ?? true }
      return (without, ended)
    }
    jobsWithoutRecipient = without
    jobsWithoutRecipientRaised.subtract(ended)
    for job in without.sorted(by: { $0.lexicographicallyPrecedes($1) })
    where jobsWithoutRecipientRaised.insert(job).inserted {
      alerts(.jobWithoutRecipient(jobID: job.lowercaseHex))
    }
  }
}

extension Connection {
  func insertRecipients(_ recipients: [JobRecipient], of job: Data) throws {
    for recipient in recipients {
      try run(
        "INSERT INTO job_recipients (job_id, node_id, prekey_id) VALUES (?1, ?2, ?3)", .blob(job),
        .text(recipient.node), .blob(recipient.prekeyID.bytes))
    }
  }

  /// The queued jobs whose payload names `node` among its recipients.
  func jobsSealed(to node: String) throws -> Set<Data> {
    Set(
      try rows(
        """
        SELECT job_recipients.job_id FROM job_recipients JOIN jobs ON jobs.job_id = job_recipients.job_id
        WHERE job_recipients.node_id = ?1 AND jobs.state = 'queued'
        """, [.text(node)]
      ) { try $0.blob(0) })
  }

  /// In ascending byte order of node id, as the box lists them.
  func recipients(of job: Data) throws -> [JobRecipient] {
    try rows(
      "SELECT node_id, prekey_id FROM job_recipients WHERE job_id = ?1 ORDER BY node_id", [.blob(job)]
    ) { row in
      guard let prekeyID = UUID(exactly: try row.blob(1)) else { throw CorruptRow() }
      return JobRecipient(node: try row.text(0), prekeyID: prekeyID)
    }
  }
}
