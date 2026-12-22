import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import Synchronization

/// Each node's clock offset as the coordinator measures it from heartbeat exchanges (docs/spec/time.md,
/// "Measurement"). For each node it holds the times of its last answer to a heartbeat that carried the time it was
/// signed at; the node's next heartbeat echoes when it signed that one and when the answer came, which completes the
/// exchange. In memory only, as sessions are: a restart starts every node with no samples.
public final class NodeClockOffsets: Sendable {
  /// The samples each estimate is the narrowest of, within the setting's range.
  public let window: Int64
  /// How far a sample may be from the estimate before the estimate starts again, within the settings' ranges.
  package let tolerance: ClockOffsetTolerance
  private let metrics: MetricRegistry
  private let nodes = Mutex<[String: NodeClock]>([:])

  private struct NodeClock {
    var estimator: ClockOffsetEstimator
    /// The last answer: when the heartbeat was signed, by the node's clock, and when the coordinator received it
    /// and replied, by its own; and the monotonic clock when it was received, which its exchange's sample is made
    /// at.
    var answered: (sentAt: Int64, receivedAt: Int64, repliedAt: Int64, elapsed: Duration)?
    /// The monotonic clock when its latest heartbeat was received, which its estimate is reported as of.
    var seen: Duration
  }

  package init(window: Int64, tolerance: ClockOffsetTolerance = .standard, metrics: MetricRegistry) {
    self.window = ClockOffsetEstimator.clamped(window)
    self.tolerance = tolerance
    self.metrics = metrics
  }

  /// Takes the exchange of a heartbeat taken from `node`, which reported `clock`, received at `receivedAt` and
  /// answered at `repliedAt`, Unix milliseconds by the coordinator's raw clock; the monotonic clock read `elapsed`
  /// when it was received.
  public func exchanged(
    by node: String, reporting clock: HeartbeatClock?, receivedAt: Int64, repliedAt: Int64,
    at elapsed: Duration
  ) {
    let id = MetricNodeID(node)
    // The gauges are set under the lock, so a heartbeat taken at the same time cannot leave an older estimate, nor
    // one of a node `retain` just forgot.
    nodes.withLock { nodes in
      var held =
        nodes[node]
        ?? NodeClock(
          estimator: ClockOffsetEstimator(
            window: window, tolerance: tolerance, interval: .seconds(JobObjects.heartbeatInterval)),
          seen: elapsed)
      held.seen = elapsed
      defer { nodes[node] = held }
      var result = clock?.lastExchange.map { echo in Self.complete(echo, in: &held) }
      if let sentAt = clock?.sentAtMilliseconds {
        // A node echoes nothing only in its first heartbeat since it started.
        if clock?.lastExchange == nil, held.estimator.reset() { result = .reset }
        held.answered = (sentAt, receivedAt, repliedAt, elapsed)
      }
      guard let id else { return }
      for result in [result, clock?.sentAtMilliseconds == nil ? .unmeasured : nil].compactMap(\.self) {
        metrics.increment(
          MetricCatalogue.nodeClockSamplesTotal, labels: [LabelValue(node: id), LabelValue(result)])
      }
      export(held.estimator.estimate(at: elapsed), of: id)
    }
  }

  /// Sets `node`'s gauges to `estimate`, or clears them with none.
  private func export(_ estimate: ClockOffsetEstimate?, of node: MetricNodeID) {
    if let estimate {
      metrics.set(
        MetricCatalogue.nodeClockOffsetSeconds, to: estimate.offsetMilliseconds / 1_000,
        labels: [LabelValue(node: node)])
      metrics.set(
        MetricCatalogue.nodeClockOffsetBoundSeconds, to: estimate.boundMilliseconds / 1_000,
        labels: [LabelValue(node: node)])
    } else {
      metrics.clear(MetricCatalogue.nodeClockOffsetSeconds, labels: [LabelValue(node: node)])
      metrics.clear(MetricCatalogue.nodeClockOffsetBoundSeconds, labels: [LabelValue(node: node)])
    }
  }

  private static func complete(_ echo: HeartbeatExchange, in held: inout NodeClock) -> ClockSampleResult {
    guard let answered = held.answered, answered.sentAt == echo.sentAtMilliseconds else { return .unmatched }
    held.answered = nil
    let exchange = ClockExchange(
      nodeSentAt: answered.sentAt, coordinatorReceivedAt: answered.receivedAt,
      coordinatorRepliedAt: answered.repliedAt, nodeReceivedAt: echo.receivedAtMilliseconds)
    return ClockSampleResult(held.estimator.add(exchange, at: answered.elapsed))
  }

  /// The estimate of `node`'s clock less the coordinator's as of its latest heartbeat, which its gauges show; nil
  /// before an exchange is taken.
  package func estimate(of node: String) -> ClockOffsetEstimate? {
    nodes.withLock { nodes in nodes[node].flatMap { $0.estimator.estimate(at: $0.seen) } }
  }

  /// Forgets every node not in `kept`, the nodes of the current roster, and clears its gauges.
  func retain(_ kept: Set<String>) {
    nodes.withLock { nodes in
      for node in nodes.keys where !kept.contains(node) {
        if let id = MetricNodeID(node) { export(nil, of: id) }
      }
      nodes = nodes.filter { kept.contains($0.key) }
    }
  }
}
