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
  /// The monotonic clock when the guard last saw a step: an answer to a heartbeat signed before it is stale.
  private var restartedAt: Duration?

  init(window: Int64, tolerance: ClockOffsetTolerance) {
    estimator = ClockOffsetEstimator(
      window: window, tolerance: tolerance, interval: .seconds(JobObjects.heartbeatInterval))
  }

  /// Takes the coordinator's `times` of the answer to a heartbeat signed at `signed`, which came when the monotonic
  /// clock read `answeredAt`. Only a heartbeat the coordinator `took` is echoed: it holds the times of no other, and
  /// a heartbeat it refused and then took when sent again would otherwise be echoed with the refusal's answer. Nil
  /// for a stale answer, to a heartbeat signed before the latest step the guard saw, which measures nothing.
  mutating func answered(_ signed: RawReading, at answeredAt: Duration, times: CoordinatorTimes, took: Bool)
    -> ClockOffsetAddition?
  {
    // Signed before the step, or at it, it would bring back a sample of the clock before it, and its echo.
    guard restartedAt.map({ signed.elapsed > $0 }) ?? true else { return nil }
    let exchange = ClockExchange(
      nodeSentAt: signed.milliseconds, coordinatorReceivedAt: times.receivedAt,
      coordinatorRepliedAt: times.repliedAt, nodeReceivedAt: signed.milliseconds(at: answeredAt))
    // Echoed even when discarded: the coordinator, which has its own times, discards it too.
    if took {
      lastExchange = HeartbeatExchange(
        sentAtMilliseconds: exchange.nodeSentAt, receivedAtMilliseconds: exchange.nodeReceivedAt)
    }
    // Made as it was signed, so its dispersion counts the whole wait for the answer.
    return estimator.add(exchange, at: signed.elapsed)
  }

  /// The estimate as the monotonic clock reads `now`.
  func estimate(at now: Duration) -> ClockOffsetEstimate? { estimator.estimate(at: now) }

  /// Drops every sample, after a step of the clock the guard saw by the monotonic clock's `elapsed`: returns whether
  /// any was held. The exchange to echo stays: its answered time is its sent time plus the monotonic clock's span,
  /// which no step moves.
  mutating func restart(at elapsed: Duration) -> Bool {
    restartedAt = elapsed
    return estimator.reset()
  }
}

extension ClockEvent {
  /// Whether the guard saw the system clock step: forward, at once or creeping, or back, falling from `ok` or
  /// `holding` into a worse state by 2 s or more. Judged in whole seconds, a fall of 1 s may be a step back of a
  /// millisecond that crossed a second; one of 2 s is a step back of more than a second.
  var isClockStep: Bool {
    switch kind {
    case .steppedForward, .driftDetected: true
    case .stateChanged:
      ((from == .ok && (to == .holding || to == .behind)) || (from == .holding && to == .behind))
        && (seconds ?? 0) >= 2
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
    let result = added.map(ClockSampleResult.init) ?? .stale
    metrics.increment(MetricCatalogue.clockSamplesTotal, labels: [LabelValue(result)])
    guard let sample = added?.sample, let estimate = clockOffset.estimate(at: answeredAt) else { return }
    metrics.set(MetricCatalogue.clockRoundTripSeconds, to: Double(sample.roundTripMilliseconds) / 1_000)
    metrics.set(MetricCatalogue.clockOffsetSeconds, to: -estimate.offsetMilliseconds / 1_000)
    metrics.set(MetricCatalogue.clockOffsetBoundSeconds, to: estimate.boundMilliseconds / 1_000)
  }

  /// Starts measuring again after a step the guard saw, which every sample before it straddles. Counted when
  /// anything was dropped.
  func restartClockMeasure(after events: [ClockEvent]) {
    guard events.contains(where: \.isClockStep), clockOffset.restart(at: environment.clockGuard.elapsed)
    else {
      return
    }
    metrics.increment(MetricCatalogue.clockSamplesTotal, labels: [LabelValue(ClockSampleResult.reset)])
    metrics.clear(MetricCatalogue.clockOffsetSeconds)
    metrics.clear(MetricCatalogue.clockOffsetBoundSeconds)
    metrics.clear(MetricCatalogue.clockRoundTripSeconds)
  }
}
