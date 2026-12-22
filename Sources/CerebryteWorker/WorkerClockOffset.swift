import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteStorage

/// The worker's measure of its clock against the coordinator's, from the answers to its heartbeats
/// (docs/spec/time.md, "Measurement"). In memory only: a restart measures again from its first answer.
struct WorkerClockOffset {
  private var estimator: ClockOffsetEstimator
  /// The last heartbeat answered with the coordinator's times, which the next heartbeat echoes.
  private(set) var lastExchange: HeartbeatExchange?

  init(window: Int64) { estimator = ClockOffsetEstimator(window: window) }

  /// Takes the coordinator's `times` of the answer to a heartbeat signed at `signed`, which came when the monotonic
  /// clock read `answeredAt`: the sample, or nil for one discarded.
  mutating func answered(_ signed: RawReading, at answeredAt: Duration, times: CoordinatorTimes)
    -> ClockOffsetSample?
  {
    let exchange = ClockExchange(
      nodeSentAt: signed.milliseconds, coordinatorReceivedAt: times.receivedAt,
      coordinatorRepliedAt: times.repliedAt, nodeReceivedAt: signed.milliseconds(at: answeredAt))
    // Echoed even when discarded: the coordinator, which has its own times, discards it too.
    lastExchange = HeartbeatExchange(
      sentAtMilliseconds: exchange.nodeSentAt, receivedAtMilliseconds: exchange.nodeReceivedAt)
    return estimator.add(exchange)
  }

  var estimate: ClockOffsetSample? { estimator.estimate }
}

extension WorkerEngine {
  /// Measures the clock from an answer to a heartbeat signed at `signed` that carried the coordinator's `times`,
  /// counted, and exports the estimate as the coordinator's clock less this one's.
  func measureClock(_ signed: RawReading, answeredAt: Duration, times: CoordinatorTimes?) {
    guard let times else { return }
    let sample = clockOffset.answered(signed, at: answeredAt, times: times)
    metrics.increment(
      MetricCatalogue.clockSamplesTotal,
      labels: [LabelValue(sample == nil ? ClockSampleResult.discarded : .taken)])
    guard let sample, let estimate = clockOffset.estimate else { return }
    metrics.set(MetricCatalogue.clockRoundTripSeconds, to: Double(sample.roundTripMilliseconds) / 1_000)
    metrics.set(MetricCatalogue.clockOffsetSeconds, to: -estimate.offsetMilliseconds / 1_000)
    metrics.set(MetricCatalogue.clockOffsetBoundSeconds, to: estimate.boundMilliseconds / 1_000)
  }
}
