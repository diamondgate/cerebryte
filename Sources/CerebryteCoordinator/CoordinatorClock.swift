import CerebryteStorage
import Logging

/// The coordinator's clock guard at work (docs/spec/time.md): its mark is written with each sweep and at shutdown.
struct CoordinatorClock: Sendable {
  let clockGuard: ClockGuard
  let logger: Logger

  /// Whether the clock's state refuses new work now (docs/spec/time.md, "States").
  var refusesWork: Bool { clockGuard.status.state.refusesWork }

  /// Writes the mark and the pending events when due. A write that fails is logged and tried again at the next
  /// sweep: the events wait, and the mark only lags.
  func checkpoint() { write { try clockGuard.checkpoint() } }

  /// Writes the mark and the pending events whatever the interval, as the coordinator stops.
  func flush() { write { try clockGuard.flush() } }

  private func write(_ body: () throws -> [ClockEvent]) {
    do {
      _ = try body()
    } catch {
      logger.error("clock_mark_write_failed", metadata: ["error": "\(error)"])
    }
  }
}
