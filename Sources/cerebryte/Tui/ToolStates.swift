/// What the client does with an operation of the API.
enum ToolState: Equatable {
  /// A tool calls it.
  case exposed
  /// No tool calls it, and none is to.
  case excluded(ExclusionReason)
  /// No tool calls it yet; the model is told so.
  case pending
}

enum ExclusionReason: String {
  case nodeOnly = "node_only"
  case roster
  case clockReset = "clock_reset"
  case enrollment
  case sessionPlumbing = "session_plumbing"
  case presenceRequired = "presence_required"
  case textFormat = "text_format"
  /// It reports only that the process is up.
  case livenessOnly = "liveness_only"
}

/// The state of every operation in the API's spec, by operationId; a new operation has none until one is chosen.
enum ToolStates {
  static let toolStates: [String: ToolState] = [
    "getMetrics": .exposed,
    "readDirectory": .exposed,
    "getNodeMetricsReport": .exposed,
    "listJobs": .exposed,
    "getJob": .exposed,
    "getSchedulingTuning": .exposed,
    "submitJob": .exposed,
    "cancelJob": .exposed,
    "claimJob": .excluded(.nodeOnly),
    "startAttempt": .excluded(.nodeOnly),
    "reportAttemptResult": .excluded(.nodeOnly),
    "reportHeartbeat": .excluded(.nodeOnly),
    "reportNodeMetrics": .excluded(.nodeOnly),
    "publishPrekey": .excluded(.nodeOnly),
    "publishRoster": .excluded(.roster),
    "publishRosterCheckpoint": .excluded(.roster),
    "publishRelayAdmission": .excluded(.roster),
    "publishClockReset": .excluded(.clockReset),
    "getEnrollmentAuthority": .excluded(.enrollment),
    "getEnrollmentResponse": .excluded(.enrollment),
    "listPendingEnrollmentRequests": .excluded(.enrollment),
    "openEnrollmentToken": .excluded(.enrollment),
    "publishEnrollmentPrekey": .excluded(.enrollment),
    "storeEnrollmentResponse": .excluded(.enrollment),
    "submitEnrollmentRequest": .excluded(.enrollment),
    "getSessionResponder": .excluded(.sessionPlumbing),
    "openSession": .excluded(.sessionPlumbing),
    "exchangeSessionFrame": .excluded(.sessionPlumbing),
    "setSchedulingTuning": .excluded(.presenceRequired),
    // getMetrics gives the same data as JSON.
    "getMetricsText": .excluded(.textFormat),
    "getHealth": .excluded(.livenessOnly),
  ]

  /// The pending operations of `states`, in order.
  static func pending(in states: [String: ToolState] = toolStates) -> [String] {
    states.filter { $0.value == .pending }.keys.sorted()
  }
}
