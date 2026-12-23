import CerebryteAPI
import CerebryteClient
import CerebryteJobs
import CerebryteProtocol
import Foundation
import Logging

/// The `cerebryte.diagnostic` job to submit.
struct DiagnosticSpec: Sendable {
  static let defaultRunSeconds: Int64 = 5
  static let defaultExitCode: Int64 = 0
  static let defaultMaxRuntimeSeconds: Int64 = 60
  static let defaultMemoryBytes: Int64 = 1 << 30
  static let defaultRetrySafety = RetrySafety.idempotent

  static let runSecondsRange = DiagnosticTask.runSecondsRange
  static let exitCodeRange = DiagnosticTask.exitCodeRange
  /// Positive, and an integer JSON carries exactly.
  static let maxRuntimeSecondsRange: ClosedRange<Int64> = 1...((1 << 53) - 1)
  static let memoryBytesRange: ClosedRange<Int64> = 1...((1 << 53) - 1)

  var runSeconds = defaultRunSeconds
  var exitCode = defaultExitCode
  var maxRuntimeSeconds = defaultMaxRuntimeSeconds
  var memoryBytes = defaultMemoryBytes
  var retrySafety = defaultRetrySafety
  /// nil leaves the job in the batch band.
  var band: Band?
}

/// A job the coordinator accepted, with what the client itself knows of how it was sealed.
struct SubmittedDiagnostic: Sendable {
  /// The signed `job-spec`, exact bytes.
  let signed: Data
  let jobID: String
  let state: Components.Schemas.JobState
  /// The nodes it is sealed to, in ascending byte order.
  let sealedTo: [String]
  /// Nodes whose grant covers the job but that are not recipients, and why.
  let leftOut: [(node: String, reason: String)]
  /// Prekeys of the directory that failed their checks, and why.
  let refused: [(node: String?, reason: String)]
}

/// A job, and the client's verdict on its result.
struct JudgedJob: Sendable {
  let job: Components.Schemas.Job
  /// nil when the job has no result.
  let judgment: Judgment?
  /// The job's JSON as the API answered it, kept when the command prints JSON.
  let answer: Data?
}

/// A node's metrics report, and when it was signed, with whether the client verified it.
struct NodeReportRead: Sendable {
  let body: NodeMetricsBody
  let signedAt: Int64
  let verified: Bool
}

/// What the commands do, apart from how they print it: each operation returns a value.
extension Invocation {
  /// Seals the job to the nodes the directory shows, records its spec and submits it; a failure to send names the
  /// job and says whether it was submitted.
  ///
  /// - Parameter sending: given the job id as the signed job is about to leave the client.
  func submitDiagnostic(_ spec: DiagnosticSpec, sending: (String) -> Void = { _ in }) async throws(Failure)
    -> SubmittedDiagnostic
  {
    let job = try await sealedJob(spec)
    try record(job)
    let submitted = try await submitted(job, sending: sending)
    return SubmittedDiagnostic(
      signed: job.signed, jobID: job.jobID, state: submitted.state, sealedTo: job.recipients,
      leftOut: job.leftOut.map { (node: $0.node, reason: $0.reason.rawValue) },
      refused: job.refused.map { (node: $0.node, reason: $0.reason) })
  }

  /// Signs a job-cancel and sends it; the job after the cancel.
  ///
  /// - Parameter sending: called as the signed cancel is about to leave the client.
  func cancel(jobID: String, sending: () -> Void = {}) async throws(Failure) -> Components.Schemas.Job {
    let requests = JobRequests(identity: identity, clock: environment.wallClock)
    let signedCancel = try signed { () throws(JobRequestError) in
      try requests.cancel(jobID, under: roster.held)
    }
    let job = try await sendingAgainOnRosterChange { () async throws(Failure) in
      try readyToSend(sending)
      let answer = try await call {
        try await api.cancelJob(path: .init(jobId: jobID), body: .signed(signedCancel))
      }
      switch answer {
      case .ok(let ok): return try decoded { try ok.body.json }
      case .default(let status, let problem): throw Self.refusal(status, problem)
      }
    }
    try JobView.require(job, is: jobID)
    return job
  }

  /// One page of the client's jobs, oldest submission first.
  func jobPage(
    state: Components.Schemas.JobState?, band: Components.Schemas.Band?, limit: Int64?, cursor: String?
  ) async throws(Failure) -> Components.Schemas.JobPage {
    try await reading { () async throws(Failure) in
      let answer = try await call {
        try await api.listJobs(query: .init(state: state, band: band, limit: limit, cursor: cursor))
      }
      switch answer {
      case .ok(let ok): return try decoded { try ok.body.json }
      case .default(let status, let problem): throw Self.refusal(status, problem)
      }
    }
  }

  /// Job `jobID` with the verdict on its result. The directory read before the verdict is asked again up to
  /// `retries` times.
  func judgedJob(_ jobID: String, retrying retries: Int = JobView.defaultPollRetries)
    async throws(Failure) -> JudgedJob
  {
    try await reading { () async throws(Failure) in
      try await judged(try await JobView.job(jobID, self), of: jobID, retrying: retries)
    }
  }

  /// The verdict on `job`, already read as job `jobID`; its JSON must still be the last answer.
  func judged(_ job: Components.Schemas.Job, of jobID: String, retrying retries: Int)
    async throws(Failure) -> JudgedJob
  {
    // Kept before the directory read the verdict makes answers.
    let answer = printsJSON ? try lastAnswerBody() : nil
    let judgment = try await JobView.judgment(on: job, of: jobID, retrying: retries, self)
    return JudgedJob(job: job, judgment: judgment, answer: answer)
  }

  /// The scheduling policy: every setting in force, its bounds, and the tuning applied.
  func schedulingTuning() async throws(Failure) -> Components.Schemas.SchedulingPolicy {
    try await reading { () async throws(Failure) in
      let answer = try await call { try await api.getSchedulingTuning() }
      switch answer {
      case .ok(let ok): return try decoded { try ok.body.json }
      case .default(let status, let problem): throw Self.refusal(status, problem)
      }
    }
  }

  /// The coordinator's metrics, from the API's JSON.
  func metricsSnapshot() async throws(Failure) -> Components.Schemas.MetricsSnapshot {
    try await reading { () async throws(Failure) in
      let answer = try await call { try await api.getMetrics() }
      switch answer {
      case .ok(let ok): return try decoded { try ok.body.json }
      case .default(let status, let problem): throw Self.refusal(status, problem)
      }
    }
  }

  /// Node `node`'s newest metrics report; with `verifying`, one that does not verify against the client's roster is
  /// refused.
  func nodeReport(_ node: String, verifying: Bool) async throws(Failure) -> NodeReportRead {
    try await reading { () async throws(Failure) in
      let report = try await fetchedReport(node)
      return verifying ? try await verified(report, of: node) : try unchecked(report)
    }
  }

  /// The job, sealed to the nodes the directory read now shows.
  private func sealedJob(_ spec: DiagnosticSpec) async throws(Failure) -> SealedJob {
    let requests = JobRequests(identity: identity, clock: environment.wallClock)
    let directory = try await readDirectory()
    let schedule = Schedule(
      jobClass: DiagnosticTask.jobClass, band: spec.band,
      resources: ResourceRequest(memoryBytes: spec.memoryBytes), retrySafety: spec.retrySafety,
      maxRuntimeSeconds: spec.maxRuntimeSeconds)
    let payload = JobPayload(
      task: .diagnostic(DiagnosticTask(runSeconds: spec.runSeconds, exitCode: spec.exitCode)))
    return try signed { () throws(JobRequestError) in
      try requests.job(
        schedule, payload: payload, prekeys: directory.prekeys.map { Data($0.data) }, under: roster.held)
    }
  }

  /// Records `job`'s spec before it is sent, so its result can be judged against it (``SubmittedJobs``), then prunes
  /// the oldest records past their use. Only once the session is open, as `sealedJob` opened it with its directory
  /// read: the coordinator took this client's hello, so this clock is at most 120 s ahead of the coordinator's, which
  /// ``SubmittedJobs/prune(at:retainingFor:)`` relies on. Keep pruning after the session opens.
  private func record(_ job: SealedJob) throws(Failure) {
    let now = wholeSeconds(environment.wallClock.now())
    do {
      try submittedJobs.record(job, at: now)
    } catch {
      throw .local(
        "state_directory_unusable: the job could not be recorded: \(error.detail); it was not submitted")
    }
    pruneSubmittedJobs(at: now)
  }

  /// Prunes one batch of the records of jobs that can no longer run, recorded longer ago than the retention. The
  /// table grows only here, so pruning here keeps up with it. A failure leaves the records as they were and the job
  /// just recorded is sent all the same, so it is only logged.
  private func pruneSubmittedJobs(at now: Int64) {
    do {
      let pruned = try submittedJobs.prune(at: now, retainingFor: jobSpecRetentionDays * 86_400)
      guard pruned > 0 else { return }
      logger.info(
        "job_specs_pruned", metadata: ["count": "\(pruned)", "retention_days": "\(jobSpecRetentionDays)"])
    } catch {
      logger.warning("job_specs_prune_failed", metadata: ["error": "\(error.detail)"])
    }
  }

  /// Sends `job`, and once more if the roster changed under it; a failure names the job and says whether it was
  /// submitted.
  private func submitted(_ job: SealedJob, sending: (String) -> Void) async throws(Failure)
    -> Components.Schemas.Job
  {
    do {
      let submitted = try await sendingAgainOnRosterChange { () async throws(Failure) in
        try readyToSend { sending(job.jobID) }
        return try await submit(job.signed)
      }
      try JobView.require(submitted, is: job.jobID)
      return submitted
    } catch {
      guard case .outcomeUnknown = error else { throw error.noting("job \(job.jobID) was not submitted") }
      throw error.noting(
        "job \(job.jobID) may have been submitted: check with `cerebryte status \(job.jobID)`")
    }
  }

  /// The last point at which an interrupted change sends nothing: it is signed, and the API not yet called.
  private func readyToSend(_ sending: () -> Void) throws(Failure) {
    environment.beforeSignedSend?()
    guard !Task.isCancelled else { throw ToolInvocations.interrupted }
    sending()
  }

  private func submit(_ job: Data) async throws(Failure) -> Components.Schemas.Job {
    let answer = try await call { try await api.submitJob(body: .signed(job)) }
    switch answer {
    case .created(let created): return try decoded { try created.body.json }
    case .ok(let ok): return try decoded { try ok.body.json }
    case .default(let status, let problem): throw Self.refusal(status, problem)
    }
  }

  /// The report's exact bytes, as the coordinator served them.
  private func fetchedReport(_ node: String) async throws(Failure) -> Data {
    let answer = try await call { try await api.getNodeMetricsReport(path: .init(nodeId: node)) }
    switch answer {
    case .ok(let ok):
      _ = try decoded { try ok.body.application_vnd_period_cerebryte_period_signed_hyphen_object }
    case .default(let status, let problem): throw Self.refusal(status, problem)
    }
    return try lastAnswerBody()
  }

  /// The report once it verifies under the roster the directory serves now: one within its freshness bound may
  /// predate the node's suspension.
  private func verified(_ report: Data, of node: String) async throws(Failure) -> NodeReportRead {
    _ = try await readDirectory()
    switch ReportCheck.verdict(on: report, of: node, under: roster.held) {
    case .verified(let body, let signedAt):
      return NodeReportRead(body: body, signedAt: signedAt, verified: true)
    case .unverified(let reason):
      throw .noted(
        .refused(reason: "report_unverified", status: nil),
        "\(reason): node \(Text.printable(node))'s report as the coordinator served it does not verify against "
          + "this client's roster; do not trust it")
    }
  }

  /// The report as served, read but not checked.
  private func unchecked(_ report: Data) throws(Failure) -> NodeReportRead {
    guard let object = try? SignedObject(parsing: report),
      let body = try? StrictJSONBody.decode(NodeMetricsBody.self, from: object.body)
    else { throw .outcomeUnknown("invalid_response") }
    return NodeReportRead(body: body, signedAt: object.header.issuedAt, verified: false)
  }
}
