import CerebryteCore
import CerebryteMetrics
import Logging
import Synchronization

/// The cap on checks of signatures nothing has authenticated yet (docs/operations.md, "Rate limits"): one for the
/// whole coordinator, since no identity is known until a check passes, so no budget can bound them. A check over it is
/// refused at once, never queued, so a flood of them holds no more cores than the cap. A refusal of an operation is
/// counted every time, and logged at most once a minute per operation; one of a check that is no operation of the API,
/// a gateway link's sign-in, is counted and logged by its caller.
package final class VerificationSlots: Sendable {
  /// Seconds between two `verification_busy` lines of one operation.
  static let windowSeconds: Int64 = 60

  private struct State {
    var running = 0
    var lines = EventWindow(seconds: VerificationSlots.windowSeconds)
  }

  private let maximum: Int64
  private let state = Mutex(State())
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration
  private let metrics: MetricRegistry
  private let logger: Logger

  package init(
    maximum: Int64, elapsed: @escaping @Sendable () -> Duration, metrics: MetricRegistry, logger: Logger
  ) {
    self.maximum = maximum
    self.elapsed = elapsed
    self.metrics = metrics
    self.logger = logger
  }

  /// Takes a slot for a check of the signatures of a request for `operation`, or of a sign-in when nil; while every
  /// slot is taken, takes none, counts and logs the refusal of an operation, and answers false. A slot taken is given
  /// back with ``give()``.
  func take(_ operation: OperationLabel?) -> Bool {
    let seconds = elapsed().components.seconds
    let refused = state.withLock { state -> Int?? in
      guard state.running >= maximum else {
        state.running += 1
        return nil
      }
      return .some(operation.flatMap { state.lines.admit($0.rawValue, at: seconds) })
    }
    guard let line = refused else { return true }
    guard let operation else { return false }
    metrics.increment(MetricCatalog.verificationBusyTotal, labels: [LabelValue(operation)])
    if let suppressed = line {
      logger.notice(
        "verification_busy",
        metadata: [
          "operation": "\(operation.rawValue)", "verifications_max": "\(maximum)",
          "suppressed": "\(suppressed)",
        ])
    }
    return false
  }

  /// Gives back a slot ``take(_:)`` took.
  func give() {
    state.withLock { $0.running -= 1 }
  }

  /// Runs `check` in a slot; nil, without running it, while every slot is taken. `operation` is nil for a check that is
  /// no operation of the API.
  package func run<T, E: Error>(_ operation: OperationLabel?, _ check: () throws(E) -> T) throws(E) -> T? {
    guard take(operation) else { return nil }
    defer { give() }
    return try check()
  }
}
