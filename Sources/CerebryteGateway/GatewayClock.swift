import CerebryteMetrics
import CerebryteSessionServer
import CerebryteStorage
import Logging
import Synchronization

/// The gateway's clock guard at work (docs/spec/time.md), as the coordinator's is, with no reset to apply: its mark is
/// written with each sweep and as the gateway stops, each event written is logged and counted and raises its alert,
/// and the guard's state is exported. It is fed no measure, so a step forward is taken once it has settled.
final class GatewayClock: Sendable {
  let clockGuard: ClockGuard
  private let alerts: AlertSink
  private let metrics: MetricRegistry
  private let logger: Logger
  private let report: Mutex<ClockReport>

  init(clockGuard: ClockGuard, alerts: AlertSink, metrics: MetricRegistry, logger: Logger) {
    self.clockGuard = clockGuard
    self.alerts = alerts
    self.metrics = metrics
    self.logger = logger
    report = Mutex(ClockReport(settings: clockGuard.settings))
  }

  /// Why the gateway refuses new work now: `clock_behind`, `clock_unconfirmed` or `clock_quarantined`; nil while its
  /// clock takes work.
  var refusalReason: String? { clockGuard.status.state.refusalReason }

  /// Writes the mark and the pending events when due. A write that fails is logged and tried again at the next
  /// sweep: the events wait, and the mark only lags.
  func checkpoint() { write { try clockGuard.checkpoint() } }

  /// Writes the mark and the pending events whatever the interval, as the gateway stops.
  func flush() { write { try clockGuard.flush() } }

  private func write(_ body: () throws -> [ClockEvent]) {
    do {
      record(try body())
    } catch {
      logger.error("clock_mark_write_failed", metadata: ["error": "\(error)"])
    }
    metrics.exportClock(clockGuard.status)
    let reads = clockGuard.takeReads()
    metrics.countClockReads(reads)
    if let line = report.withLock({ $0.report(reads) }) {
      logger.warning("\(line.token)", metadata: line.metadata.mapValues { .string($0) })
    }
  }

  /// Counts, logs and raises the alerts of the events just written, oldest first.
  private func record(_ events: [ClockEvent]) {
    metrics.countClockEvents(events)
    let (lines, raised) = report.withLock { $0.report(events, at: clockGuard.elapsed) }
    for line in lines {
      let metadata = line.metadata.mapValues { Logger.MetadataValue.string($0) }
      if line.isWarning {
        logger.warning("\(line.token)", metadata: metadata)
      } else {
        logger.info("\(line.token)", metadata: metadata)
      }
    }
    for alert in raised {
      switch alert {
      case .clockBehind(let behindSeconds, let highWater):
        alerts.raise(.clockBehind, ["behind_seconds": "\(behindSeconds)", "high_water": "\(highWater)"])
      case .clockSteppedForward(let stepSeconds, let settleSeconds):
        alerts.raise(
          .clockSteppedForward, ["step_seconds": "\(stepSeconds)", "settle_seconds": "\(settleSeconds)"])
      }
    }
  }
}
