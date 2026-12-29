import CerebryteCore
import CerebryteMetrics
import CerebryteSessionServer
import Logging
import Synchronization

/// Reads and signed requests travel in a session (docs/spec/session.md, "Use"): each operation that must is refused
/// `session_required` outside one, from its operation, before its body is read and before the clock is looked at, so
/// nothing of it is read, verified or charged. Only the operations a session may carry but need not (`optional`) and
/// those it never carries are answered outside one; through a relay neither an `optional` one nor a `direct` one is
/// (``transportRefusal(of:)``). The rule depends on the listener a request arrived on, never on the caller's address
/// or anything the request claims. A refusal is counted every time, and logged at most once a minute per operation:
/// anyone can send one, as often as they like.
final class SessionRequirement: Sendable {
  /// Seconds between two `session_required` lines of one operation.
  static let windowSeconds: Int64 = 60

  /// The operations refused outside a session from their operation: every one that must travel in a session, by its
  /// name, so one with no label of its own is refused all the same. A read's handler refuses it again, for want of a
  /// reader (``RequestPrincipal``), so it fails closed whatever comes first.
  static let refusedOutsideSessions: Set<String> = Set(
    RecordedHandlers.routes.values.filter { $0.use == .required }.map(\.operation))

  private let lines = Mutex(EventWindow(seconds: SessionRequirement.windowSeconds))
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration
  private let metrics: MetricRegistry
  private let logger: Logger
  private let transportRefusals: TransportRefusals

  init(elapsed: @escaping @Sendable () -> Duration, metrics: MetricRegistry, logger: Logger) {
    self.elapsed = elapsed
    self.metrics = metrics
    self.logger = logger
    transportRefusals = TransportRefusals(elapsed: elapsed, metrics: metrics, logger: logger)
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

  /// Every operation by its name, with how it travels.
  private static let routes: [String: SessionRoute] = Dictionary(
    uniqueKeysWithValues: RecordedHandlers.routes.values.map { ($0.operation, $0) })

  /// `transport_not_allowed` for a request for `operation` that its origin may not ask, inside a session or outside
  /// one (``SessionRoute/admits(from:inSession:)``): checked before ``refusal(of:)``, from the operation alone, so
  /// nothing of the request is read. An operation with no route is refused too. Counted, and logged as the window
  /// allows. Nil when it is answered.
  func transportRefusal(of operation: OperationLabel) -> APIProblem? {
    let inSession = RequestPrincipal.current != nil
    guard
      let route = Self.routes[operation.rawValue],
      route.admits(from: RequestOrigin.effective, inSession: inSession)
    else { return transportRefusals.refused(operation.rawValue, inSession: inSession) }
    return nil
  }
}

/// Requests refused `transport_not_allowed`, as their origin may not ask their operation: each counted in
/// `transport_refusals_total{operation}`, and logged as `transport_not_allowed` at most once a minute per operation,
/// with the refusals not logged since: anyone who reaches a relay can send one as often as they like.
final class TransportRefusals: Sendable {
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

  /// Counts and logs the refusal of a request for `operation`, inside a session or outside one, and answers it. Every
  /// operation has a label, as a test holds the labels to the spec's operations and the routes to the spec.
  func refused(_ operation: String, inSession: Bool) -> APIProblem {
    if let label = OperationLabel(rawValue: operation) {
      metrics.increment(MetricCatalog.transportRefusalsTotal, labels: [LabelValue(label)])
    }
    let seconds = elapsed().components.seconds
    if let suppressed = lines.withLock({ $0.admit(operation, at: seconds) }) {
      logger.notice(
        "transport_not_allowed",
        metadata: ["operation": "\(operation)", "in_session": "\(inSession)", "suppressed": "\(suppressed)"])
    }
    return .transportNotAllowed
  }
}
