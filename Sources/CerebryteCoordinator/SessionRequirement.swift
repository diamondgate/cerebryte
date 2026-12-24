import CerebryteCore
import CerebryteMetrics
import Logging
import Synchronization

/// Signed requests travel in a session (docs/spec/session.md, "Use"): each operation that must is refused
/// `session_required` outside one, from its operation alone, before its body is read, so nothing of it is read,
/// verified or charged. Only the operations a session may carry but need not (`optional`) and those it never carries
/// are answered outside one. The rule never depends on the caller's address. A refusal is counted every time, and
/// logged at most once a minute per operation: anyone can send one, as often as they like.
final class SessionRequirement: Sendable {
  /// Seconds between two `session_required` lines of one operation.
  static let windowSeconds: Int64 = 60

  /// The operations refused outside a session from their operation alone: every signed one that must travel in a
  /// session, by its name, so one with no label of its own is refused all the same. A read that must is refused by
  /// its handler instead, for want of a reader (``RequestPrincipal``): it has no body to leave unread.
  static let refusedOutsideSessions: Set<String> = Set(
    RecordedHandlers.routes.filter { $0.key.method != .get && $0.value.use == .required }.map(
      \.value.operation))

  private let lines = Mutex(EventWindow(seconds: SessionRequirement.windowSeconds))
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration
  private let metrics: MetricRegistry
  private let logger: Logger

  init(elapsed: @escaping @Sendable () -> Duration, metrics: MetricRegistry, logger: Logger) {
    self.elapsed = elapsed
    self.metrics = metrics
    self.logger = logger
  }

  /// `session_required` for a request for `operation` that came outside a session and may not; counted, and logged
  /// as the window allows. Nil when it is answered.
  func refusal(of operation: OperationLabel) -> APIProblem? {
    guard RequestPrincipal.current == nil, Self.refusedOutsideSessions.contains(operation.rawValue) else {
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
