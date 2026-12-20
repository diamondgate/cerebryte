import ArgumentParser
import CerebryteAPI
import CerebryteClient
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import Foundation
import Logging
import OpenAPIRuntime

struct Submit: Command {
  static let configuration = CommandConfiguration(
    abstract: "Submit a cerebryte.diagnostic job, its payload sealed to the nodes that may run it.",
    discussion: """
      Reads the directory through the session, checks every node's prekey against the client's own roster, seals \
      the payload to each node whose grant covers the job, signs the job spec and submits it. Prints the job id, \
      the nodes it is sealed to and any left out. With no node to seal to, nothing is signed or sent. With --wait, \
      polls the job until it ends or its outcome is unknown, then prints it as status does; it gives up once the \
      job could no longer be running. The exit status says whether the command ran, not how the job ended. With \
      --json, what the client knows of the submission is written to standard error as a line of JSON, before any \
      wait.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "How long the task waits before it reports, 0 to 86400.")
  var runSeconds: Int64 = 5

  @Option(help: "The exit code the task reports, 0 to 255.")
  var exitCode: Int64 = 0

  @Option(help: "The job's maximum runtime; past it the worker stops it as failed.")
  var maxRuntimeSeconds: Int64 = 60

  @Option(help: "The memory the job asks for, in bytes.")
  var memoryBytes: Int64 = 1 << 30

  @Option(help: "idempotent, side_effects or checkpointed.")
  var retrySafety = RetrySafety.idempotent

  @Option(help: "interactive, ci, batch or background. Default: batch.")
  var band: Band?

  @Flag(help: "Wait for the job to end, then print it as status does.")
  var wait = false

  @Option(help: "While waiting, how many times in a row a poll that failed is asked again, 0 to 10.")
  var pollRetries = 3

  /// How long past the job's expiry and maximum runtime --wait goes on: the coordinator's runtime grace, and as long
  /// again for its sweep and the worker's report.
  static let waitGraceSeconds: Int64 = 600

  func validate() throws { try JobView.validate(pollRetries: pollRetries) }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      let job = try await sealedJob(invocation)
      try record(job, invocation)
      let submitted = try await submitted(job, invocation)
      do throws(Failure) {
        try await follow(job, submitted, invocation)
      } catch {
        throw error.noting("job \(job.jobID) was submitted; see it with `cerebryte status \(job.jobID)`")
      }
    }
  }

  /// Sends `job`, and once more if the roster changed under it; a failure names the job and says whether it was
  /// submitted.
  private func submitted(_ job: SealedJob, _ invocation: Invocation) async throws(Failure)
    -> Components.Schemas.Job
  {
    do {
      let submitted = try await invocation.sendingAgainOnRosterChange { () async throws(Failure) in
        try await submit(job.signed, invocation)
      }
      try JobView.require(submitted, is: job.jobID)
      return submitted
    } catch {
      guard case .outcomeUnknown = error else { throw error.noting("job \(job.jobID) was not submitted") }
      throw error.noting(
        "job \(job.jobID) may have been submitted: check with `cerebryte status \(job.jobID)`")
    }
  }

  /// Reports the job submitted, then waits for it if asked.
  private func follow(_ job: SealedJob, _ submitted: Components.Schemas.Job, _ invocation: Invocation)
    async throws(Failure)
  {
    if global.json { try invocation.writeLine(json: SubmissionLine(job)) }
    if !global.json || !wait {
      try report(job, submitted, invocation)
    }
    guard wait else { return }
    try await JobView.await(
      job.jobID, until: try waitDeadline(job), retrying: pollRetries, invocation)
  }

  /// When the job could no longer be running, by its own spec: its expiry, its maximum runtime and the grace.
  private func waitDeadline(_ job: SealedJob) throws(Failure) -> Int64 {
    guard let header = try? SignedObject(parsing: job.signed).header else {
      throw .local("the job signed does not parse")
    }
    return header.expiresAt + maxRuntimeSeconds + Self.waitGraceSeconds
  }

  /// Records `job`'s spec before it is sent, so its result can be judged against it (``SubmittedJobs``).
  private func record(_ job: SealedJob, _ invocation: Invocation) throws(Failure) {
    do {
      try invocation.submittedJobs.record(job, at: wholeSeconds(invocation.environment.wallClock.now()))
    } catch {
      throw .local(
        "state_directory_unusable: the job could not be recorded: \(error.detail); it was not submitted")
    }
  }

  /// The job, sealed to the nodes the directory read now shows.
  private func sealedJob(_ invocation: Invocation) async throws(Failure) -> SealedJob {
    let requests = JobRequests(identity: invocation.identity, clock: invocation.environment.wallClock)
    let directory = try await invocation.readDirectory()
    let schedule = Schedule(
      jobClass: DiagnosticTask.jobClass, band: band, resources: ResourceRequest(memoryBytes: memoryBytes),
      retrySafety: retrySafety, maxRuntimeSeconds: maxRuntimeSeconds)
    let payload = JobPayload(task: .diagnostic(DiagnosticTask(runSeconds: runSeconds, exitCode: exitCode)))
    return try signed { () throws(JobRequestError) in
      try requests.job(
        schedule, payload: payload, prekeys: directory.prekeys.map { Data($0.data) },
        under: invocation.roster.held)
    }
  }

  private func submit(_ job: Data, _ invocation: Invocation) async throws(Failure) -> Components.Schemas.Job {
    let answer = try await invocation.call { try await invocation.api.submitJob(body: .signed(job)) }
    switch answer {
    case .created(let created): return try invocation.decoded { try created.body.json }
    case .ok(let ok): return try invocation.decoded { try ok.body.json }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
  }

  private func report(_ job: SealedJob, _ submitted: Components.Schemas.Job, _ invocation: Invocation)
    throws(Failure)
  {
    guard !global.json else { return try invocation.printAnswer() }
    var lines = [
      "job_id: \(job.jobID)",
      "state: \(submitted.state.rawValue)",
      "sealed_to: \(job.recipients.joined(separator: ", "))",
    ]
    for leftOut in job.leftOut {
      lines.append("left_out: \(leftOut.node) (\(leftOut.reason.rawValue))")
    }
    for refused in job.refused {
      lines.append("prekey_refused: \(refused.node ?? "unnamed") (\(refused.reason))")
    }
    invocation.print(lines: lines)
  }
}

struct Status: Command {
  static let configuration = CommandConfiguration(
    abstract: "Show one of your jobs, with its result once a worker reported one.",
    discussion: """
      The coordinator's word on the job's state is advisory. The result is the worker's own signed attempt-result: \
      it is called verified only once its signature checks out against the client's roster, for this job and an \
      attempt the job lists as that node's, from a node the client's own record of the job spec says the job was \
      sealed to, whose grant and labels covered the spec's class and labels. Otherwise it is marked unverified, \
      with the reason, and is not to be trusted; so is the result of a job this client holds no spec of. With \
      --json the API's JSON is printed and the verdict is written to standard error as a line of JSON.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The job id: 64 lowercase hex digits, as submit printed it.")
  var jobID: String

  @Option(
    help: "How many times in a row the directory read before a verdict is asked again when it fails, 0 to 10."
  )
  var pollRetries = 3

  func validate() throws {
    try JobView.validate(jobID)
    try JobView.validate(pollRetries: pollRetries)
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      try await invocation.reading { () async throws(Failure) in
        try await JobView.show(
          try await JobView.job(jobID, invocation), of: jobID, retrying: pollRetries, invocation)
      }
    }
  }
}

struct Jobs: Command {
  static let configuration = CommandConfiguration(
    abstract: "List your jobs, oldest submission first.",
    discussion: "One page at a time; give the next cursor printed to see the next page.")

  @OptionGroup var global: GlobalOptions

  @Option(help: "Only jobs in this state.")
  var state: Components.Schemas.JobState?

  @Option(help: "Only jobs in this band.")
  var band: Components.Schemas.Band?

  @Option(help: "The most jobs to list, 1 to 100. Default: the coordinator's.")
  var limit: Int64?

  @Option(help: "The next cursor a previous page printed.")
  var cursor: String?

  func validate() throws {
    if let limit, !(1...100).contains(limit) { throw ValidationError("--limit must be 1 to 100.") }
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      try await invocation.reading { () async throws(Failure) in try await list(invocation) }
    }
  }

  private func list(_ invocation: Invocation) async throws(Failure) {
    let answer = try await invocation.call {
      try await invocation.api.listJobs(query: .init(state: state, band: band, limit: limit, cursor: cursor))
    }
    let page: Components.Schemas.JobPage
    switch answer {
    case .ok(let ok): page = try invocation.decoded { try ok.body.json }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
    guard !global.json else { return try invocation.printAnswer() }
    var lines = page.jobs.map { job in
      "\(job.job_id)  \(job.state.rawValue)  \(job.band.rawValue)  \(job.job_class)  "
        + Text.time(job.submitted_at)
    }
    if page.jobs.isEmpty { lines.append("no jobs") }
    if let next = page.next_cursor { lines.append("next_cursor: \(next)") }
    invocation.print(lines: lines)
  }
}

struct Cancel: Command {
  static let configuration = CommandConfiguration(
    abstract: "Cancel one of your jobs.",
    discussion: """
      Signs a job-cancel and sends it. A queued or offered job is cancelled at once; a running one moves to \
      cancel_requested and its worker, which checks the cancel itself, stops it. Prints the job after the cancel.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The job id: 64 lowercase hex digits, as submit printed it.")
  var jobID: String

  func validate() throws { try JobView.validate(jobID) }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      let requests = JobRequests(identity: invocation.identity, clock: invocation.environment.wallClock)
      let cancel = try signed { () throws(JobRequestError) in
        try requests.cancel(jobID, under: invocation.roster.held)
      }
      let job = try await invocation.sendingAgainOnRosterChange { () async throws(Failure) in
        let answer = try await invocation.call {
          try await invocation.api.cancelJob(path: .init(jobId: jobID), body: .signed(cancel))
        }
        switch answer {
        case .ok(let ok): return try invocation.decoded { try ok.body.json }
        case .default(let status, let problem): throw Invocation.refusal(status, problem)
        }
      }
      try JobView.require(job, is: jobID)
      guard !global.json else { return try invocation.printAnswer() }
      invocation.print(lines: ["job_id: \(job.job_id)", "state: \(job.state.rawValue) (\(job.state_reason))"])
    }
  }
}

/// Reading and showing one job.
enum JobView {
  static func validate(pollRetries: Int) throws {
    guard (0...10).contains(pollRetries) else { throw ValidationError("--poll-retries must be 0 to 10.") }
  }

  static func validate(_ jobID: String) throws {
    guard Data(lowercaseHex: jobID, count: 32) != nil else {
      throw ValidationError("The job id must be 64 lowercase hex digits.")
    }
  }

  /// Job `jobID` as the coordinator holds it; an answer about any other job is refused.
  static func job(_ jobID: String, _ invocation: Invocation) async throws(Failure) -> Components.Schemas.Job {
    try await invocation.reading { () async throws(Failure) in
      let answer = try await invocation.call { try await invocation.api.getJob(path: .init(jobId: jobID)) }
      switch answer {
      case .ok(let ok):
        let job = try invocation.decoded { try ok.body.json }
        try require(job, is: jobID)
        return job
      case .default(let status, let problem): throw Invocation.refusal(status, problem)
      }
    }
  }

  /// Refuses an answer about another job than `jobID`, the one asked about or signed: a coordinator could answer with
  /// any job it holds, and a result is judged only for the job it is signed for.
  static func require(_ job: Components.Schemas.Job, is jobID: String) throws(Failure) {
    guard job.job_id == jobID else { throw .outcomeUnknown("invalid_response") }
  }

  /// Polls the job until it ends, or waits on its operator, then shows it; gives up at `deadline`, in Unix seconds.
  /// A poll that failed is asked again, up to `retries` times in a row: a read changes nothing.
  static func await(
    _ jobID: String, until deadline: Int64, retrying retries: Int, _ invocation: Invocation
  ) async throws(Failure) {
    var job = try await polled(jobID, retrying: retries, invocation)
    while !isSettled(job.state) {
      try await pause(invocation)
      guard wholeSeconds(invocation.environment.wallClock.now()) < deadline else {
        throw .waitEnded(jobID: jobID, deadline: deadline)
      }
      job = try await polled(jobID, retrying: retries, invocation)
    }
    try await show(job, of: jobID, retrying: retries, invocation)
  }

  /// Job `jobID`, asked again after a pause when no answer came back or the coordinator was not reached. An answer
  /// that came back but is not the job's (`invalid_response`) is not asked again.
  private static func polled(_ jobID: String, retrying retries: Int, _ invocation: Invocation)
    async throws(Failure) -> Components.Schemas.Job
  {
    try await retrying(retries, invocation) { () async throws(Failure) in try await job(jobID, invocation) }
  }

  /// `read`, asked again after a pause, up to `retries` times in a row, when it failed for want of an answer.
  private static func retrying<Output>(
    _ retries: Int, _ invocation: Invocation, _ read: () async throws(Failure) -> Output
  ) async throws(Failure) -> Output {
    var failures = 0
    while true {
      do {
        return try await read()
      } catch {
        failures += 1
        guard failures <= retries, isTransient(error) else { throw error }
      }
      try await pause(invocation)
    }
  }

  private static func isTransient(_ failure: Failure) -> Bool {
    switch failure {
    case .unreachable: true
    case .readUnanswered(let reason): reason != "invalid_response"
    default: false
    }
  }

  private static func pause(_ invocation: Invocation) async throws(Failure) {
    do {
      try await invocation.environment.sleeper.sleep(for: invocation.environment.pollInterval)
    } catch {
      throw .local("wait_stopped: the wait was stopped; the job goes on")
    }
  }

  private static func isSettled(_ state: Components.Schemas.JobState) -> Bool {
    [.succeeded, .failed, .cancelled, .expired, .outcome_unknown].contains(state)
  }

  /// Prints the job, and the verdict on its result: in text, or, for `--json`, the API's JSON with the verdict on
  /// standard error. The directory read before the verdict is asked again up to `retries` times.
  static func show(
    _ job: Components.Schemas.Job, of jobID: String, retrying retries: Int, _ invocation: Invocation
  ) async throws(Failure) {
    // The job's JSON, kept before the directory read the verdict makes answers.
    let answer = invocation.printsJSON ? try invocation.lastAnswerBody() : nil
    let judgment = try await judgment(on: job, of: jobID, retrying: retries, invocation)
    if let answer {
      try invocation.printAnswer(answer)
      try invocation.writeLine(json: VerdictLine(judgment))
      return
    }
    var lines = [
      "job_id: \(job.job_id)",
      "state: \(job.state.rawValue) (\(job.state_reason))",
      "class: \(job.job_class)",
      "band: \(job.band.rawValue)",
      "submitter: \(job.submitter)",
      "submitted_at: \(Text.time(job.submitted_at))",
      "expires_at: \(Text.time(job.expires_at))",
    ]
    for attempt in job.attempts {
      let ended = attempt.ended_at.map { " ended \(Text.time($0))" } ?? ""
      let reason = attempt.end_reason.map { " (\($0))" } ?? ""
      lines.append("attempt \(attempt.number): \(attempt.node_id) \(attempt.state.rawValue)\(reason)\(ended)")
    }
    lines.append("result: \(judgment?.verdict.text ?? "none")")
    if let judgment, let failure = judgment.rosterRefreshFailure {
      lines.append(
        "roster: not refreshed (\(failure)); the result was judged under the roster held, version "
          + "\(judgment.rosterVersion)")
    }
    invocation.print(lines: lines)
  }

  /// The spec this client recorded for `jobID`. One return per branch: no `let` assigned in a `do` with a pattern
  /// `catch`, which a Swift 6.3 optimizer pass crashes on.
  private static func recordedSpec(of jobID: String, _ invocation: Invocation) throws(Failure) -> Data? {
    do {
      return try invocation.submittedJobs.spec(of: jobID)
    } catch {
      throw .local("state_directory_unusable: \(error.detail)")
    }
  }

  /// The verdict on the job's result object, if it has one, under the roster the directory serves now: a roster
  /// still within its freshness bound may predate the signer's revocation, or its enrollment. When the directory
  /// cannot be read, the result is judged under the roster held, which the session found within its bound, and the
  /// judgment says so.
  private static func judgment(
    on job: Components.Schemas.Job, of jobID: String, retrying retries: Int, _ invocation: Invocation
  ) async throws(Failure) -> Judgment? {
    guard let result = job.result_object.map({ Data($0.data) }) else { return nil }
    let refreshFailure = try await rosterRefreshFailure(retrying: retries, invocation)
    let spec = try recordedSpec(of: jobID, invocation)
    let attempts = job.attempts.map { (number: $0.number, node: $0.node_id) }
    let held = invocation.roster.held
    return Judgment(
      verdict: ResultCheck.verdict(
        on: result, of: jobID, spec: spec, submitter: invocation.identity.id, attempts: attempts, under: held),
      rosterRefreshFailure: refreshFailure, rosterVersion: held.head.rosterVersion)
  }

  /// Reads the directory, asked again up to `retries` times; why it failed in the end, or nil once it was read.
  private static func rosterRefreshFailure(retrying retries: Int, _ invocation: Invocation)
    async throws(Failure) -> String?
  {
    do {
      _ = try await retrying(retries, invocation) { () async throws(Failure) in
        try await invocation.readDirectory()
      }
      return nil
    } catch {
      // A wait stopped while it paused stops the command; any other failure leaves the roster as held.
      if error.token == "wait_stopped" { throw error }
      return error.token
    }
  }
}

/// A verdict, and whether the roster it was judged under was refreshed from the directory first.
private struct Judgment {
  let verdict: ResultVerdict
  /// Why the directory read failed; nil once it was read.
  let rosterRefreshFailure: String?
  let rosterVersion: UInt64
}

/// What `submit --json` writes to standard error once the job is submitted: what the client itself knows of it.
private struct SubmissionLine: Encodable {
  struct LeftOut: Encodable {
    let node: String
    let reason: String
  }

  struct Refused: Encodable {
    let node: String?
    let reason: String

    func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(node, forKey: .node)
      try container.encode(reason, forKey: .reason)
    }

    private enum CodingKeys: String, CodingKey { case node, reason }
  }

  let job_id: String
  let submitted = true
  let sealed_to: [String]
  let left_out: [LeftOut]
  let prekey_refused: [Refused]

  init(_ job: SealedJob) {
    job_id = job.jobID
    sealed_to = job.recipients
    left_out = job.leftOut.map { LeftOut(node: $0.node, reason: $0.reason.rawValue) }
    prekey_refused = job.refused.map { Refused(node: $0.node, reason: $0.reason) }
  }
}

/// What `status --json` writes to standard error: the client's verdict on the job's result, null when it has none.
private struct VerdictLine: Encodable {
  struct Result: Encodable {
    let verdict: String
    let node: String?
    let attempt: Int64?
    let outcome: String?
    let exit_code: Int64?
    /// Why it is unverified; for a verified result, the worker's own reason, if it gave one.
    let reason: String?
    /// Whether the roster was refreshed from the directory before the result was judged.
    let roster_refreshed: Bool
    /// Why it was not, if it was not.
    let roster_refresh_failure: String?
  }

  let result: Result?

  init(_ judgment: Judgment?) {
    let refreshed = judgment?.rosterRefreshFailure == nil
    let failure = judgment?.rosterRefreshFailure
    switch judgment?.verdict {
    case .verified(let body, let node)?:
      result = Result(
        verdict: "verified", node: node, attempt: body.attempt, outcome: body.outcome.rawValue,
        exit_code: body.exitCode, reason: body.reason, roster_refreshed: refreshed,
        roster_refresh_failure: failure)
    case .unverified(let reason)?:
      result = Result(
        verdict: "unverified", node: nil, attempt: nil, outcome: nil, exit_code: nil, reason: reason,
        roster_refreshed: refreshed, roster_refresh_failure: failure)
    case nil:
      result = nil
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(result, forKey: .result)
  }

  private enum CodingKeys: String, CodingKey { case result }
}

extension ResultVerdict {
  fileprivate var text: String {
    switch self {
    case .verified(let body, let node):
      let exit = body.exitCode.map { ", exit code \($0)" } ?? ""
      let reason = body.reason.map { ", \($0)" } ?? ""
      return
        "verified, signed by \(node) for attempt \(body.attempt): \(body.outcome.rawValue)\(exit)\(reason)"
    case .unverified(let reason):
      return "unverified (\(reason)): this client could not verify it; do not trust it"
    }
  }
}

/// A request signed here, or why it was not.
func signed<T>(_ request: () throws(JobRequestError) -> T) throws(Failure) -> T {
  do {
    return try request()
  } catch {
    switch error {
    case .presenceRequired: throw .refused(reason: error.reason, status: nil)
    case .invalidJob(let detail): throw .usage("the job is refused: \(detail)")
    case .invalidJobID: throw .usage("the job id must be 64 lowercase hex digits")
    case .notSealed(let sealing): throw .refused(reason: sealing.rawValue, status: nil)
    case .signingFailed:
      throw .local("signing_failed: the client's key did not sign the request; nothing was sent")
    }
  }
}

extension Components.RequestBodies.SignedObject {
  static func signed(_ object: Data) -> Self {
    .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(object))
  }
}

extension RetrySafety: ExpressibleByArgument {}
extension Band: ExpressibleByArgument {
  /// `urgent` is assigned by job class, never asked for.
  public static var allValueStrings: [String] { allCases.filter { $0 != .urgent }.map(\.rawValue) }
}
extension Components.Schemas.JobState: ExpressibleByArgument {}
extension Components.Schemas.Band: ExpressibleByArgument {}
