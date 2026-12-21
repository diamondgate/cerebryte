import CerebryteJobs
import CerebryteMetrics
import CerebryteStorage
import Logging
import Synchronization

/// The coordinator's clock guard at work (docs/spec/time.md): its mark is written with each sweep and at shutdown,
/// each event written is logged and counted and raises its alert, and the guard's state is exported.
final class CoordinatorClock: Sendable {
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

  /// Writes the mark and the pending events when due. A write that fails is logged and tried again at the next
  /// sweep: the events wait, and the mark only lags.
  func checkpoint() { write { try clockGuard.checkpoint() } }

  /// Writes the mark and the pending events whatever the interval, as the coordinator stops.
  func flush() { write { try clockGuard.flush() } }

  /// Applies `reset` to this coordinator's mark (docs/spec/time.md, "Reset"), as `nodeID`, its enrolled id, with
  /// the clocks' agreement held to the backwards limit. What it writes is logged, counted and raised at once.
  func apply(_ reset: ClockReset, as nodeID: String) throws(ClockResetRefusal) {
    let limit = Duration.seconds(clockGuard.settings.backwardsLimitSeconds)
    let events = try clockGuard.applyReset(reset, nodeID: nodeID, agreementLimit: limit)
    metrics.increment(MetricCatalogue.clockResetAppliedTotal)
    record(events)
    export(clockGuard.status)
    alerts.raise(
      .clockResetApplied,
      [
        "replaced_high_water": "\(reset.replacesHighWater)", "high_water": "\(clockGuard.status.highWater)",
        "reset_hash": "\(reset.object.contentHash.lowercaseHex)",
      ])
  }

  private func write(_ body: () throws -> [ClockEvent]) {
    do {
      record(try body())
    } catch {
      logger.error("clock_mark_write_failed", metadata: ["error": "\(error)"])
    }
    export(clockGuard.status)
  }

  /// Counts, logs and raises the alerts of the events just written, oldest first.
  private func record(_ events: [ClockEvent]) {
    for event in events {
      metrics.increment(MetricCatalogue.clockEventsTotal, labels: [LabelValue(ClockEventLabel(event.kind))])
    }
    let (lines, raised) = report.withLock { $0.report(events) }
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

  private func export(_ status: ClockStatus) {
    let current = ClockStateLabel(status.state)
    for state in ClockStateLabel.allCases {
      metrics.set(MetricCatalogue.clockState, to: state == current ? 1 : 0, labels: [LabelValue(state)])
    }
    metrics.set(MetricCatalogue.clockHighWaterTimestampSeconds, to: Double(status.highWater))
    metrics.set(MetricCatalogue.clockBehindSeconds, to: Double(status.behindSeconds))
  }
}

extension ClockStateLabel {
  init(_ state: ClockState) {
    switch state {
    case .ok: self = .ok
    case .holding: self = .holding
    case .behind: self = .behind
    case .unconfirmed: self = .unconfirmed
    case .quarantined: self = .quarantined
    }
  }
}

extension ClockEventLabel {
  init(_ kind: ClockEvent.Kind) {
    switch kind {
    case .started: self = .started
    case .stateChanged: self = .stateChanged
    case .steppedForward: self = .steppedForward
    case .startUnconfirmed: self = .startUnconfirmed
    case .restored: self = .restored
    case .driftDetected: self = .driftDetected
    case .resetApplied: self = .resetApplied
    case .quarantineCompleted: self = .quarantineCompleted
    }
  }
}
