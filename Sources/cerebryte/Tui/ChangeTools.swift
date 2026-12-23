import CerebryteAgent
import CerebryteJobs

/// The tools that change state, each through a request signed by the operator.
enum ChangeTools {
  /// The API operations each tool calls.
  static let operations: [String: [String]] = [
    "submitDiagnostic": ["readDirectory", "submitJob"], "cancelJob": ["cancelJob"],
  ]

  /// What a tool's approval card says it signs.
  struct SignedRequest {
    /// The API operation the signed request is for.
    let operation: String
    /// Whether the request makes a job, whose id is known only once the request is signed.
    let makesJob: Bool
  }

  static let signedRequests: [String: SignedRequest] = [
    "submitDiagnostic": SignedRequest(operation: "submitJob", makesJob: true),
    "cancelJob": SignedRequest(operation: "cancelJob", makesJob: false),
  ]

  /// The value a submission signs for each argument not given, as `DiagnosticSpec` and the job's schedule have it:
  /// a schedule without a band is in the batch band.
  static let submitDefaults: [String: JSONValue] = [
    "run_seconds": .integer(DiagnosticSpec.defaultRunSeconds),
    "exit_code": .integer(DiagnosticSpec.defaultExitCode),
    "max_runtime_seconds": .integer(DiagnosticSpec.defaultMaxRuntimeSeconds),
    "memory_bytes": .integer(DiagnosticSpec.defaultMemoryBytes),
    "retry_safety": .string(DiagnosticSpec.defaultRetrySafety.rawValue),
    "band": .string(Band.batch.rawValue),
  ]

  static func all(_ invocations: ToolInvocations) -> [Tool] {
    [submitDiagnostic(invocations), cancelJob(invocations)]
  }

  private static func submitDiagnostic(_ invocations: ToolInvocations) -> Tool {
    tool(
      "submitDiagnostic",
      "Submits a cerebryte.diagnostic job, a test task that waits and then exits with the code asked for, its "
        + "payload sealed to the nodes that may run it. Returns the job id, its state, the nodes it is sealed to, "
        + "those left out and the prekeys refused.",
      [
        number(
          "run_seconds", DiagnosticSpec.runSecondsRange,
          "Seconds the task waits before it reports; \(DiagnosticSpec.defaultRunSeconds) if not given."),
        number(
          "exit_code", DiagnosticSpec.exitCodeRange,
          "The exit code the task reports; \(DiagnosticSpec.defaultExitCode) if not given."),
        number(
          "max_runtime_seconds", DiagnosticSpec.maxRuntimeSecondsRange,
          "The job's maximum runtime in seconds, past which it is stopped as failed; "
            + "\(DiagnosticSpec.defaultMaxRuntimeSeconds) if not given. The coordinator may refuse a value its "
            + "policy does not allow."),
        number(
          "memory_bytes", DiagnosticSpec.memoryBytesRange,
          "The memory the job asks for, in bytes; \(DiagnosticSpec.defaultMemoryBytes) if not given. The "
            + "coordinator may refuse a value its policy does not allow."),
        Parameter(
          name: "retry_safety", kind: .enumeration(RetrySafety.allCases.map(\.rawValue)), required: false,
          description:
            "Whether the job may run again; \(DiagnosticSpec.defaultRetrySafety.rawValue) if not given."
        ),
        Parameter(
          name: "band", kind: .enumeration(Band.allValueStrings), required: false,
          description: "The job's priority band; batch if not given."),
      ],
      touchPossible: true,
      resolve: { input in
        guard case .object(let given) = input else { return input }
        return .object(given.merging(submitDefaults) { given, _ in given })
      }
    ) { input in
      var spec = DiagnosticSpec()
      spec.runSeconds = input.integer("run_seconds") ?? spec.runSeconds
      spec.exitCode = input.integer("exit_code") ?? spec.exitCode
      spec.maxRuntimeSeconds = input.integer("max_runtime_seconds") ?? spec.maxRuntimeSeconds
      spec.memoryBytes = input.integer("memory_bytes") ?? spec.memoryBytes
      spec.retrySafety = input.string("retry_safety").flatMap(RetrySafety.init) ?? spec.retrySafety
      spec.band = input.string("band").flatMap(Band.init)
      var sentJobID: String?
      let submitted = await invocations.change { (invocation) async throws(Failure) in
        try await invocation.submitDiagnostic(spec) { sentJobID = $0 }
      }
      switch submitted {
      case .success(let job): return .result(Projection.submitted(job), untrusted: [])
      case .failure(let failure):
        return ToolFailure.outcome(for: failure, sent: sentJobID != nil, jobID: sentJobID)
      }
    }
  }

  private static func cancelJob(_ invocations: ToolInvocations) -> Tool {
    tool(
      "cancelJob",
      "Cancels one of your jobs: a queued or offered one at once, while a running one is told to stop. Returns "
        + "the job's state after the cancel and why.",
      [
        Parameter(
          name: "job_id", kind: .string(maxLength: 64), required: true,
          description: "The job id: 64 lowercase hex digits.")
      ],
      touchPossible: false
    ) { input in
      let jobID = input.string("job_id") ?? ""
      do {
        try JobView.validate(jobID)
      } catch {
        return .refused(reason: "\(error)")
      }
      var sent = false
      let cancelled = await invocations.change { (invocation) async throws(Failure) in
        try await invocation.cancel(jobID: jobID) { sent = true }
      }
      switch cancelled {
      case .success(let job):
        let (value, untrusted) = Projection.cancelled(job)
        return .result(value, untrusted: untrusted)
      case .failure(let failure): return ToolFailure.outcome(for: failure, sent: sent, jobID: jobID)
      }
    }
  }

  private static func number(_ name: String, _ range: ClosedRange<Int64>, _ description: String) -> Parameter
  {
    Parameter(
      name: name, kind: .integer(min: Int(range.lowerBound), max: Int(range.upperBound)), required: false,
      description: description)
  }

  private static func tool(
    _ name: String, _ description: String, _ parameters: [Parameter], touchPossible: Bool,
    resolve: @escaping @Sendable (JSONValue) -> JSONValue = { $0 },
    run: @escaping @Sendable (JSONValue) async -> ToolOutcome
  ) -> Tool {
    Tool(
      definition: ToolDefinition(
        name: name, description: description, parameters: parameters, effect: .signedChange,
        touchPossible: touchPossible),
      handler: ClosureHandler(call: run), resolve: resolve)
  }
}
