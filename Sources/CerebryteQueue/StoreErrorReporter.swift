import CerebryteCore
import CerebryteMetrics
import CerebryteStorage
import Synchronization

/// Where the queue reports the storage error behind each `store_unavailable`: every one is counted, and one of each
/// kind is noticed per window, so a full disk costs a count per request and not a log line. The notice carries the
/// number of that kind not noticed since the last.
final class StoreErrorReporter: Sendable {
  /// Seconds between two notices of one kind.
  static let logWindowSeconds: Int64 = 60

  private let metrics: MetricRegistry
  private let notices: @Sendable (QueueNotice) -> Void
  private let now: @Sendable () -> Int64
  private let window = Mutex(EventWindow(seconds: StoreErrorReporter.logWindowSeconds))

  init(
    metrics: MetricRegistry, notices: @escaping @Sendable (QueueNotice) -> Void,
    now: @escaping @Sendable () -> Int64
  ) {
    self.metrics = metrics
    self.notices = notices
    self.now = now
  }

  func report(_ error: any Error) {
    let kind = (error as? SQLiteError)?.kind.rawValue ?? StoreErrorKind.other.rawValue
    metrics.increment(
      MetricCatalog.storeErrorsTotal, labels: [LabelValue(StoreErrorKind(rawValue: kind) ?? .other)])
    guard let suppressed = window.withLock({ $0.admit(kind, at: now()) }) else { return }
    notices(.storeError(error, suppressed: suppressed))
  }
}
