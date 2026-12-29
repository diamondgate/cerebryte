import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteQueue
import CerebryteSessionServer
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
  private let resetRefusals: Mutex<EventWindow>
  private let resetAgreementLimit: Duration

  /// - Parameter resetAgreementMilliseconds: how far ahead of the system clock a reset of its own mark may be
  ///   issued: the coordinator's refuse limit, `clock_offset_refuse_milliseconds`.
  init(
    clockGuard: ClockGuard, alerts: AlertSink, metrics: MetricRegistry, logger: Logger,
    resetRefusalLogWindow: Int64 = CoordinatorServer.defaultClockResetRefusalLogWindow,
    resetAgreementMilliseconds: Int64 = ClockOffsetLimitSettings.defaults.refuseMilliseconds
  ) {
    self.clockGuard = clockGuard
    resetAgreementLimit = .milliseconds(resetAgreementMilliseconds)
    self.alerts = alerts
    self.metrics = metrics
    self.logger = logger
    report = Mutex(ClockReport(settings: clockGuard.settings))
    resetRefusals = Mutex(EventWindow(seconds: resetRefusalLogWindow))
  }

  /// The number of `clock_reset_refused` lines for `reason` suppressed since the last one logged, when this one is
  /// logged; nil when it is suppressed. Anyone can publish a reset, and the coordinator takes one naming itself even
  /// while its clock refuses work, so the window is measured on the monotonic clock, which passes while guarded time
  /// stands at the mark.
  func resetRefusalToLog(_ reason: String) -> Int? {
    let now = clockGuard.elapsed.components.seconds
    return resetRefusals.withLock { $0.admit(reason, at: now) }
  }

  /// Writes the mark and the pending events when due. A write that fails is logged and tried again at the next
  /// sweep: the events wait, and the mark only lags.
  func checkpoint() { write { try clockGuard.checkpoint() } }

  /// Writes the mark and the pending events whatever the interval, as the coordinator stops.
  func flush() { write { try clockGuard.flush() } }

  /// Applies `reset` to this coordinator's mark (docs/spec/time.md, "Reset"), as `nodeID`, its enrolled id, with
  /// the clocks' agreement held to its refuse limit, and the guard holding that to the backwards limit. What it
  /// writes is logged, counted and raised at once.
  func apply(_ reset: ClockReset, as nodeID: String) throws(ClockResetRefusal) {
    let events = try clockGuard.applyReset(reset, nodeID: nodeID, agreementLimit: resetAgreementLimit)
    metrics.increment(MetricCatalog.clockResetAppliedTotal)
    record(events)
    metrics.exportClock(clockGuard.status)
    alerts.raise(
      .clockResetApplied,
      [
        "replaced_high_water": "\(reset.replacesHighWater)", "high_water": "\(clockGuard.status.highWater)",
        "reset_hash": "\(reset.object.contentHash.lowercaseHex)",
      ])
  }

  /// Carries out the quarantine a reset began, if one is pending (docs/spec/time.md, "Quarantine"): ends every
  /// session, drops what is dated ahead of the new time, then ends the quarantine. A step that fails is logged and
  /// the whole is carried out again at the next sweep; each step done changes nothing the second time.
  func carryOutQuarantine(queue: JobQueue, sessions: SessionStore?) async {
    guard clockGuard.status.state == .quarantined else { return }
    sessions?.closeAll(.clockReset)
    do throws(QueueRejection) {
      let dated = try await queue.quarantineDatedAhead(after: clockGuard.latestReset)
      for moved in dated.moved {
        logger.info("dated_ahead_moved", metadata: ["column": "\(moved.column)", "count": "\(moved.count)"])
      }
      for dropped in dated.dropped {
        var metadata: Logger.Metadata = [
          "object_type": "\(dropped.objectType.name)", "issued_at": "\(dropped.issuedAt)",
        ]
        if let node = dropped.nodeID { metadata["node_id"] = "\(node)" }
        logger.info("dated_ahead_dropped", metadata: metadata)
      }
    } catch {
      logger.error("clock_quarantine_failed", metadata: ["reason": "\(error.reason)"])
      return
    }
    write { try clockGuard.completeQuarantine() }
  }

  private func write(_ body: () throws -> [ClockEvent]) {
    do {
      record(try body())
    } catch {
      logger.error("clock_mark_write_failed", metadata: ["error": "\(error)"])
    }
    metrics.exportClock(clockGuard.status)
    recordReads()
  }

  /// Counts and logs what the guard's readings met since the last write, whether or not the write succeeded.
  private func recordReads() {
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
