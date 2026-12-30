import CerebryteCore
import CerebryteMetrics
import Logging
import Synchronization

/// One kind of budget for every identity: a minute's worth to spend at once, refilled at its rate per minute. Kept as
/// the time each identity's budget is whole again, so a budget costs one value and refills by time passing alone.
package struct IdentityBudgets: Sendable {
  /// The budgets kept at most: the most sessions the coordinator can be set to hold, so each identity that could
  /// hold one has a budget kept. Only an identity a roster names is charged, so the rosters bound them too.
  static let identities = 4_096

  /// The time one spend takes to refill.
  private let interval: Duration
  /// How far ahead of now a budget's whole time may be and still take one more: a minute's worth less one.
  private let tolerance: Duration
  private let capacity: Int
  private var wholeAt: [String: Duration] = [:]

  package init(perMinute: Int64, identities: Int = Self.identities) {
    interval = .seconds(60) / Int(perMinute)
    tolerance = .seconds(60) - interval
    capacity = identities
  }

  /// The budgets kept now.
  var held: Int { wholeAt.count }

  /// Spends one of `identity`'s budget at `now`; when it has none left, spends nothing and answers how long until it
  /// has one.
  package mutating func spend(_ identity: String, at now: Duration) -> Duration? {
    let whole = max(wholeAt[identity] ?? now, now)
    guard whole - now <= tolerance else { return whole - now - tolerance }
    if wholeAt[identity] == nil { makeRoom(at: now) }
    wholeAt[identity] = whole + interval
    return nil
  }

  /// What ``spend(_:at:)`` would answer for `identity` at `now`, spending nothing: nil when it would spend one, or
  /// how long until it has one.
  package func wait(toSpend identity: String, at now: Duration) -> Duration? {
    let whole = max(wholeAt[identity] ?? now, now)
    return whole - now <= tolerance ? nil : whole - now - tolerance
  }

  /// At the cap, drops every budget whole by `now`, which is the same as none kept; failing that, ends the one
  /// nearest whole, which loses the least spent. The identity settles a tie, so the choice never depends on
  /// dictionary order.
  private mutating func makeRoom(at now: Duration) {
    guard wholeAt.count >= capacity,
      let nearest = wholeAt.min(by: { ($0.value, $0.key) < ($1.value, $1.key) })
    else { return }
    if nearest.value <= now {
      wholeAt = wholeAt.filter { $0.value > now }
    } else {
      wholeAt[nearest.key] = nil
    }
  }
}

/// Each identity's request and handshake budgets (docs/operations.md, "Rate limits"), in memory only, so a restart
/// makes every budget whole. Charged only once a signature or a session authenticated the identity, so no stranger
/// can spend another's. A refusal is counted every time, and logged and raised at most once a minute.
package final class RateLimits: Sendable {
  /// Seconds between two `rate_limited` lines of one identity and scope, or two `identity_rate_limited` alerts of one
  /// identity: the budgets' own period.
  static let windowSeconds: Int64 = 60
  /// The identities, and (identity, scope) pairs, whose refusals are windowed at once.
  static let windowKeys = 1_024

  private struct State {
    var requests: IdentityBudgets
    var handshakes: IdentityBudgets
    var lines = EventWindow(seconds: RateLimits.windowSeconds, capacity: RateLimits.windowKeys)
    var alerts = EventWindow(seconds: RateLimits.windowSeconds, capacity: RateLimits.windowKeys)
  }

  private let state: Mutex<State>
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration
  private let metrics: MetricRegistry
  private let alerts: AlertSink
  private let logger: Logger

  package init(
    settings: RateLimitSettings, elapsed: @escaping @Sendable () -> Duration, metrics: MetricRegistry,
    alerts: AlertSink, logger: Logger
  ) {
    state = Mutex(
      State(
        requests: IdentityBudgets(perMinute: settings.requestsPerMinute),
        handshakes: IdentityBudgets(perMinute: settings.handshakesPerMinute)))
    self.elapsed = elapsed
    self.metrics = metrics
    self.alerts = alerts
    self.logger = logger
  }

  /// A charge refused: who for, how long to wait, and the counts not logged and not raised since, when this one is.
  struct Refusal: Sendable {
    let scope: RateLimitScope
    let identity: String
    let wait: Int64
    let line: Int?
    let alert: Int?
  }

  /// Charges one of `scope` to `identity`, which a signature or a session has authenticated; when it is over its
  /// budget, charges nothing and answers the seconds to wait.
  package func charge(_ scope: RateLimitScope, to identity: String) -> Int64? {
    guard let refusal = spend(scope, by: identity) else { return nil }
    report(refusal)
    return refusal.wait
  }

  /// Charges as ``charge(_:to:)`` does, but leaves a refusal to ``report(_:)``: for a caller holding a lock of its
  /// own, which reports it once it lets go.
  func spend(_ scope: RateLimitScope, by identity: String) -> Refusal? {
    let now = elapsed()
    let seconds = now.components.seconds
    return state.withLock { state -> Refusal? in
      let wait =
        switch scope {
        case .request: state.requests.spend(identity, at: now)
        case .handshake: state.handshakes.spend(identity, at: now)
        }
      guard let wait else { return nil }
      return Refusal(
        scope: scope, identity: identity, wait: Self.retryAfterSeconds(wait),
        line: state.lines.admit("\(scope.rawValue) \(identity)", at: seconds),
        alert: state.alerts.admit(identity, at: seconds))
    }
  }

  /// Counts `refusal`, and logs and raises it unless its window holds it back.
  func report(_ refusal: Refusal) {
    metrics.increment(MetricCatalog.rateLimitRefusalsTotal, labels: [LabelValue(refusal.scope)])
    if let suppressed = refusal.line {
      logger.notice(
        "rate_limited",
        metadata: [
          "peer": "\(refusal.identity)", "scope": "\(refusal.scope.rawValue)",
          "retry_after_seconds": "\(refusal.wait)", "suppressed": "\(suppressed)",
        ])
    }
    if let suppressed = refusal.alert {
      alerts.raise(
        .identityRateLimited,
        ["peer": "\(refusal.identity)", "scope": "\(refusal.scope.rawValue)", "suppressed": "\(suppressed)"])
    }
  }

  /// `wait` in whole seconds, rounded up, and at least one: what `Retry-After` can say.
  static func retryAfterSeconds(_ wait: Duration) -> Int64 {
    let (seconds, attoseconds) = wait.components
    return max(1, seconds + (attoseconds > 0 ? 1 : 0))
  }
}
