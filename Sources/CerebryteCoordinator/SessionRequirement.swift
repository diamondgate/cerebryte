import CerebryteCore
import CerebryteMetrics
import Logging
import Synchronization

/// Whether signed requests must travel in a session: `require_sessions` (docs/operations.md, "Coordinator
/// settings"). While they must, each operation a session may carry but need not is refused `session_required` outside
/// one, from its operation alone, before its body is read, except the few answered outside a session whatever the
/// setting. The rule never depends on the caller's address. A refusal is counted every time, and logged at most once a
/// minute per operation: anyone can send one, as often as they like.
final class SessionRequirement: Sendable {
  /// Seconds between two `session_required` lines of one operation.
  static let windowSeconds: Int64 = 60

  /// The signed operations answered outside a session even while sessions are required: the directory read, which a
  /// client needs before it can check a handshake; and the roster authority's roster, roster checkpoint and clock
  /// reset, whose signers hold no session to send them in. Each authenticates itself, and is checked against replay.
  static let answeredOutsideSessions: Set<String> = [
    OperationLabel.readDirectory, .publishRoster, .publishRosterCheckpoint, .publishClockReset,
  ].reduce(into: []) { $0.insert($1.rawValue) }

  /// The operations refused outside a session while sessions are required: every other one a session may carry, but
  /// need not. By the operation's name, so one with no label of its own is refused all the same.
  static let refusedOutsideSessions: Set<String> = Set(
    RecordedHandlers.routes.values.filter { $0.use == .optional }.map(\.operation)
  ).subtracting(answeredOutsideSessions)

  let isRequired: Bool
  private let lines = Mutex(EventWindow(seconds: SessionRequirement.windowSeconds))
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration
  private let metrics: MetricRegistry
  private let logger: Logger

  init(
    isRequired: Bool, elapsed: @escaping @Sendable () -> Duration, metrics: MetricRegistry, logger: Logger
  ) {
    self.isRequired = isRequired
    self.elapsed = elapsed
    self.metrics = metrics
    self.logger = logger
  }

  /// `session_required` for a request for `operation` that came outside a session while sessions are required and
  /// it may not; counted, and logged as the window allows. Nil when it is answered.
  func refusal(of operation: OperationLabel) -> APIProblem? {
    guard isRequired, RequestPrincipal.current == nil,
      Self.refusedOutsideSessions.contains(operation.rawValue)
    else {
      return nil
    }
    metrics.increment(MetricCatalog.sessionRequiredTotal, labels: [LabelValue(operation)])
    let seconds = elapsed().components.seconds
    if let suppressed = lines.withLock({ $0.admit(operation.rawValue, at: seconds) }) {
      logger.notice(
        "session_required", metadata: ["operation": "\(operation.rawValue)", "suppressed": "\(suppressed)"])
    }
    return .sessionRequired
  }
}
