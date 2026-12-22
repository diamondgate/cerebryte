import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteStorage

/// The worker's measure of its clock against the coordinator's, from the answers to its heartbeats
/// (docs/spec/time.md, "Measurement"). In memory only: a restart measures again from its first answer.
struct WorkerClockOffset {
  private var estimator: ClockOffsetEstimator
  /// The last heartbeat the coordinator took and answered with its times, which the next heartbeat echoes.
  private(set) var lastExchange: HeartbeatExchange?

  init(window: Int64) { estimator = ClockOffsetEstimator(window: window) }

  /// Takes the coordinator's `times` of the answer to a heartbeat signed at `signed`, which came when the monotonic
  /// clock read `answeredAt`. Only a heartbeat the coordinator `took` is echoed: it holds the times of no other, and
  /// a heartbeat it refused and then took when sent again would otherwise be echoed with the refusal's answer.
  mutating func answered(_ signed: RawReading, at answeredAt: Duration, times: CoordinatorTimes, took: Bool)
    -> ClockOffsetAddition
  {
    let exchange = ClockExchange(
      nodeSentAt: signed.milliseconds, coordinatorReceivedAt: times.receivedAt,
      coordinatorRepliedAt: times.repliedAt, nodeReceivedAt: signed.milliseconds(at: answeredAt))
    // Echoed even when discarded: the coordinator, which has its own times, discards it too.
    if took {
      lastExchange = HeartbeatExchange(
        sentAtMilliseconds: exchange.nodeSentAt, receivedAtMilliseconds: exchange.nodeReceivedAt)
    }
    return estimator.add(exchange)
  }

  var estimate: ClockOffsetSample? { estimator.estimate }

  /// Drops every sample and the exchange to echo, after a step of the clock: returns whether any sample was held.
  mutating func restart() -> Bool {
    lastExchange = nil
    return estimator.reset()
  }
}

extension ClockEvent {
  /// Whether the guard saw the system clock step: forward, at once or creeping, or back behind the mark.
  var isClockStep: Bool {
    switch kind {
    case .steppedForward, .driftDetected: true
    case .stateChanged: to == .holding || to == .behind
    case .started, .startUnconfirmed, .restored, .resetApplied, .quarantineCompleted: false
    }
  }
}

extension WorkerEngine {
  /// Measures the clock from an answer to a heartbeat signed at `signed` that carried the coordinator's `times`,
  /// counted, and exports the estimate as the coordinator's clock less this one's. `took` says the coordinator
  /// took the heartbeat rather than refused it.
  func measureClock(_ signed: RawReading, answeredAt: Duration, times: CoordinatorTimes?, took: Bool) {
    guard let times else { return }
    let added = clockOffset.answered(signed, at: answeredAt, times: times, took: took)
    metrics.increment(MetricCatalogue.clockSamplesTotal, labels: [LabelValue(ClockSampleResult(added))])
    guard let sample = added.sample, let estimate = clockOffset.estimate else { return }
    metrics.set(MetricCatalogue.clockRoundTripSeconds, to: Double(sample.roundTripMilliseconds) / 1_000)
    metrics.set(MetricCatalogue.clockOffsetSeconds, to: -estimate.offsetMilliseconds / 1_000)
    metrics.set(MetricCatalogue.clockOffsetBoundSeconds, to: estimate.boundMilliseconds / 1_000)
  }

  /// Starts measuring again after a step the guard saw, which every sample before it straddles: the next heartbeat
  /// echoes nothing, so the coordinator starts again too. Counted when anything was dropped.
  func restartClockMeasure(after events: [ClockEvent]) {
    guard events.contains(where: \.isClockStep), clockOffset.restart() else { return }
    metrics.increment(MetricCatalogue.clockSamplesTotal, labels: [LabelValue(ClockSampleResult.reset)])
    metrics.clear(MetricCatalogue.clockOffsetSeconds)
    metrics.clear(MetricCatalogue.clockOffsetBoundSeconds)
    metrics.clear(MetricCatalogue.clockRoundTripSeconds)
  }
}
