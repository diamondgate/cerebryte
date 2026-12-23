import CerebryteAPI
import CerebryteAgent
import CerebryteMetrics

/// The tools that read the fleet and change nothing.
enum ReadTools {
  /// The API operations each tool calls.
  static let operations: [String: [String]] = [
    "fleetHealth": ["getMetrics"], "listNodes": ["readDirectory", "getMetrics"],
    "nodeReport": ["getNodeMetricsReport", "readDirectory"], "listJobs": ["listJobs"],
    "getJob": ["getJob", "readDirectory"], "getPolicy": ["getSchedulingTuning"],
  ]

  static func all(_ invocations: ToolInvocations) -> [Tool] {
    [
      fleetHealth(invocations), listNodes(invocations), nodeReport(invocations), listJobs(invocations),
      getJob(invocations), getPolicy(invocations),
    ]
  }

  private static func fleetHealth(_ invocations: ToolInvocations) -> Tool {
    tool(
      "fleetHealth",
      "Returns how many nodes are alive, suspect or lost (of those heard from), how many unfinished jobs are "
        + "in each state, and the longest time since a node's last heartbeat."
    ) { _ in
      await reading(invocations) { (invocation) async throws(Failure) in
        Answer(Projection.fleetHealth(try await invocation.metricsSnapshot()))
      }
    }
  }

  private static func listNodes(_ invocations: ToolInvocations) -> Tool {
    tool(
      "listNodes",
      "Returns every node of the fleet: its id, kind and the seconds since its last heartbeat, if it was heard "
        + "from. Node labels come back apart, as untrusted text. How many are alive, suspect or lost is in "
        + "fleetHealth, not here."
    ) { _ in
      await reading(invocations) { (invocation) async throws(Failure) in
        // Brings the roster held up to date.
        _ = try await invocation.readDirectory()
        let metrics = try await invocation.metricsSnapshot()
        let nodes = invocation.roster.held.head.document.identities.filter { $0.kind == .node }
          .sorted { $0.id < $1.id }
        return Answer(Projection.nodes(nodes, metrics: metrics), untrusted: Projection.labels(of: nodes))
      }
    }
  }

  private static func nodeReport(_ invocations: ToolInvocations) -> Tool {
    tool(
      "nodeReport",
      "Returns one node's newest metrics report, once verified as the node's own: when it was made, and each "
        + "metric with its sample count and up to 20 samples.",
      [Parameter(name: "node", kind: .string(maxLength: 128), required: true, description: "The node's id.")]
    ) { input in
      let node = input.string("node") ?? ""
      guard let id = MetricNodeID(node) else {
        return .refused(reason: "The node id must be a node's roster id, and not other.")
      }
      return await reading(invocations) { (invocation) async throws(Failure) in
        let read = try await invocation.nodeReport(node, verifying: true)
        return Answer(Projection.report(read, of: id))
      }
    }
  }

  private static func listJobs(_ invocations: ToolInvocations) -> Tool {
    tool(
      "listJobs",
      "Returns one page of your jobs, oldest submission first, and a next_cursor when more follow.",
      [
        Parameter(
          name: "state", kind: .enumeration(Components.Schemas.JobState.allCases.map(\.rawValue)),
          required: false, description: "Only jobs in this state."),
        Parameter(
          name: "band", kind: .enumeration(Components.Schemas.Band.allCases.map(\.rawValue)),
          required: false, description: "Only jobs in this priority band."),
        Parameter(
          name: "limit", kind: .integer(min: 1, max: 100), required: false,
          description: "The most jobs to return."),
        Parameter(
          name: "cursor", kind: .string(maxLength: 256), required: false,
          description: "The next_cursor of the page before."),
      ]
    ) { input in
      let state = input.string("state").flatMap(Components.Schemas.JobState.init)
      let band = input.string("band").flatMap(Components.Schemas.Band.init)
      let limit = input.integer("limit")
      let cursor = input.string("cursor")
      return await reading(invocations) { (invocation) async throws(Failure) in
        let (value, untrusted) = Projection.jobs(
          try await invocation.jobPage(state: state, band: band, limit: limit, cursor: cursor))
        return Answer(value, untrusted: untrusted)
      }
    }
  }

  private static func getJob(_ invocations: ToolInvocations) -> Tool {
    tool(
      "getJob",
      "Returns one of your jobs: its state and why, and its result once one was reported, saying whether the "
        + "result was verified as the node's own.",
      [
        Parameter(
          name: "job_id", kind: .string(maxLength: 64), required: true,
          description: "The job id: 64 lowercase hex digits.")
      ]
    ) { input in
      let jobID = input.string("job_id") ?? ""
      do {
        try JobView.validate(jobID)
      } catch {
        return .refused(reason: "\(error)")
      }
      return await reading(invocations) { (invocation) async throws(Failure) in
        let (value, untrusted) = Projection.job(try await invocation.judgedJob(jobID))
        return Answer(value, untrusted: untrusted)
      }
    }
  }

  private static func getPolicy(_ invocations: ToolInvocations) -> Tool {
    tool(
      "getPolicy",
      "Returns the scheduling policy: every setting in force, its bounds, and who tuned it and when."
    ) { _ in
      await reading(invocations) { (invocation) async throws(Failure) in
        let policy = try await invocation.schedulingTuning()
        let devices = Set(invocation.roster.held.head.document.identities.map(\.id))
        let (value, untrusted) = try Projection.policy(policy, devices: devices)
        return Answer(value, untrusted: untrusted)
      }
    }
  }

  private static func tool(
    _ name: String, _ description: String, _ parameters: [Parameter] = [],
    run: @escaping @Sendable (JSONValue) async -> ToolOutcome
  ) -> Tool {
    Tool(
      definition: ToolDefinition(
        name: name, description: description, parameters: parameters, effect: .read, touchPossible: false),
      handler: ClosureHandler(call: run))
  }

  /// The plain values a call returns, so that nothing of its invocation outlives it.
  private struct Answer: Sendable {
    let value: JSONValue
    let untrusted: [UntrustedText]

    init(_ value: JSONValue, untrusted: [UntrustedText] = []) {
      self.value = value
      self.untrusted = untrusted
    }
  }

  private static func reading(
    _ invocations: ToolInvocations, _ body: (Invocation) async throws(Failure) -> Answer
  ) async -> ToolOutcome {
    switch await invocations.read(body) {
    case .success(let answer): .result(answer.value, untrusted: answer.untrusted)
    case .failure(let failure): ToolFailure.outcome(for: failure, sent: false)
    }
  }
}

/// A tool that runs a closure.
struct ClosureHandler: ToolHandler {
  let call: @Sendable (JSONValue) async -> ToolOutcome

  func run(_ input: JSONValue) async -> ToolOutcome { await call(input) }
}

extension JSONValue {
  func string(_ key: String) -> String? {
    guard case .string(let text) = self[key] else { return nil }
    return text
  }

  func integer(_ key: String) -> Int64? {
    guard case .integer(let number) = self[key] else { return nil }
    return number
  }
}
