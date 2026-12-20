import ArgumentParser
import CerebryteAPI
import CerebryteClient
import CerebryteDeviceEnrollment
import CerebryteJobs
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
      polls the job until it ends or its outcome is unknown, then prints it as status does. The exit status says \
      whether the command ran, not how the job ended.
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

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      let job = try await sealedJob(invocation)
      let submitted = try await invocation.sendingAgainOnRosterChange { () async throws(Failure) in
        try await submit(job.signed, invocation)
      }
      try JobView.require(submitted, is: job.jobID)
      if !global.json || !wait {
        try report(job, submitted, invocation)
      }
      guard wait else { return }
      try await JobView.await(job.jobID, invocation)
    }
  }

  /// The job, sealed to the nodes the directory read now shows.
  private func sealedJob(_ invocation: Invocation) async throws(Failure) -> SealedJob {
    let requests = JobRequests(identity: invocation.identity, clock: invocation.environment.wallClock)
    let directory = try await invocation.sendingAgainOnRosterChange { () async throws(Failure) in
      let request = try signed { () throws(JobRequestError) in
        try requests.directoryRequest(under: invocation.roster.held)
      }
      return try await read(request, invocation)
    }
    let delivered = try invocation.decoded {
      DeliveredRosters(
        rosters: directory.rosters.map { Data($0.data) },
        rosterVersion: try DeliveredRosters.version(directory.roster_version),
        checkpoint: directory.roster_checkpoint.map { Data($0.data) })
    }
    do {
      try invocation.roster.receive(delivered)
    } catch {
      throw Failure(error)
    }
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

  private func read(_ request: Data, _ invocation: Invocation) async throws(Failure)
    -> Components.Schemas.Directory
  {
    let answer = try await invocation.call {
      try await invocation.api.readDirectory(body: .signed(request))
    }
    switch answer {
    case .ok(let ok): return try invocation.decoded { try ok.body.json }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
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
      it is called verified only once its signature checks out against the client's roster, as signed by a node \
      allowed to report results, for this job and an attempt the job lists as that node's. Otherwise it is \
      marked unverified, with the reason, and is not to be trusted. With --json the API's JSON is printed and the \
      verdict is written to standard error.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The job id: 64 lowercase hex digits, as submit printed it.")
  var jobID: String

  func validate() throws { try JobView.validate(jobID) }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      try await JobView.show(try await JobView.job(jobID, invocation), of: jobID, invocation)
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
      let answer = try await invocation.call {
        try await invocation.api.listJobs(
          query: .init(state: state, band: band, limit: limit, cursor: cursor))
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
  static func validate(_ jobID: String) throws {
    guard Data(lowercaseHex: jobID, count: 32) != nil else {
      throw ValidationError("The job id must be 64 lowercase hex digits.")
    }
  }

  /// Job `jobID` as the coordinator holds it; an answer about any other job is refused.
  static func job(_ jobID: String, _ invocation: Invocation) async throws(Failure) -> Components.Schemas.Job {
    let answer = try await invocation.call { try await invocation.api.getJob(path: .init(jobId: jobID)) }
    let job: Components.Schemas.Job
    switch answer {
    case .ok(let ok): job = try invocation.decoded { try ok.body.json }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
    try require(job, is: jobID)
    return job
  }

  /// Refuses an answer about another job than `jobID`, the one asked about or signed: a coordinator could answer with
  /// any job it holds, and a result is judged only for the job it is signed for.
  static func require(_ job: Components.Schemas.Job, is jobID: String) throws(Failure) {
    guard job.job_id == jobID else { throw .outcomeUnknown("invalid_response") }
  }

  /// Polls the job until it ends, or waits on its operator, then shows it.
  static func await(_ jobID: String, _ invocation: Invocation) async throws(Failure) {
    var job = try await job(jobID, invocation)
    while !isSettled(job.state) {
      do {
        try await invocation.environment.sleeper.sleep(for: invocation.environment.pollInterval)
      } catch {
        throw .local("wait_stopped: the job goes on; see it with `cerebryte status \(jobID)`")
      }
      job = try await self.job(jobID, invocation)
    }
    try await show(job, of: jobID, invocation)
  }

  private static func isSettled(_ state: Components.Schemas.JobState) -> Bool {
    [.succeeded, .failed, .cancelled, .expired, .outcome_unknown].contains(state)
  }

  /// Prints the job, and the verdict on its result: in text, or, for `--json`, the API's JSON with the verdict on
  /// standard error.
  static func show(_ job: Components.Schemas.Job, of jobID: String, _ invocation: Invocation)
    async throws(Failure)
  {
    let verdict = await verdict(on: job, of: jobID, invocation)
    guard !invocation.printsJSON else {
      try invocation.printAnswer()
      if let verdict { invocation.environment.terminal.write("result: \(verdict.text)\n", to: .error) }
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
    lines.append("result: \(verdict?.text ?? "none")")
    invocation.print(lines: lines)
  }

  /// The verdict on the job's result object, if it has one. One that does not verify under the roster held is
  /// checked again once the directory brought a newer roster, as for a worker enrolled since.
  private static func verdict(on job: Components.Schemas.Job, of jobID: String, _ invocation: Invocation)
    async
    -> ResultVerdict?
  {
    guard let result = job.result_object.map({ Data($0.data) }) else { return nil }
    let attempts = job.attempts.map { (number: $0.number, node: $0.node_id) }
    let first = ResultCheck.verdict(
      on: result, of: jobID, attempts: attempts, under: invocation.roster.held)
    guard case .unverified = first else { return first }
    let before = invocation.roster.held.head.contentHash
    try? await invocation.roster.refresh(through: invocation.carrier)
    guard invocation.roster.held.head.contentHash != before else { return first }
    return ResultCheck.verdict(on: result, of: jobID, attempts: attempts, under: invocation.roster.held)
  }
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
      return "unverified (\(reason)): the worker's signature does not check out; do not trust this result"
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
