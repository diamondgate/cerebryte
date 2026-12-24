import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import Synchronization

/// Each node's clock offset as the coordinator measures it from heartbeat exchanges (docs/spec/time.md,
/// "Measurement"). For each node it holds the times of its last answer to a heartbeat that carried the time it was
/// signed at; the node's next heartbeat echoes when it signed that one and when the answer came, which completes the
/// exchange. Each heartbeat's reading of the offset moves the node's standing against its limits (docs/spec/time.md,
/// "Limits"). In memory only, as sessions are: a restart starts every node with no samples, and with no standing
/// until it is heard again.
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
    var judge: ClockStandingJudge
    /// The latest reading's figures, which a refusal for the standing carries.
    var figures: ClockOffsetFigures?
    /// The monotonic clock when it was first heard, or when its time was started again, which the time it has
    /// been heard `unmeasured` is counted from: it stands so from first heard until a reading moves it, and
    /// never again until it is forgotten.
    var since: Duration
    /// Whether it has been reported as left `unmeasured`, which is done once.
    var reportedUnmeasured = false
  }

  package init(window: Int64, tolerance: ClockOffsetTolerance = .standard, metrics: MetricRegistry) {
    self.window = ClockOffsetEstimator.clamped(window)
    self.tolerance = tolerance
    self.metrics = metrics
  }

  /// Notes a heartbeat taken from `node`: a node first heard since the coordinator started stands `unmeasured`
  /// until an exchange measures it.
  func heard(_ node: String, at elapsed: Duration) {
    nodes.withLock { nodes in
      guard nodes[node] == nil else { return }
      nodes[node] = newClock(of: node, at: elapsed)
      exportStandings(of: nodes)
    }
  }

  private func newClock(of node: String, at elapsed: Duration) -> NodeClock {
    let judge = ClockStandingJudge()
    if let id = MetricNodeID(node) { export(judge.standing, of: id) }
    return NodeClock(
      estimator: ClockOffsetEstimator(
        window: window, tolerance: tolerance, interval: .seconds(JobObjects.heartbeatInterval)),
      seen: elapsed, judge: judge, figures: nil, since: elapsed)
  }

  /// Takes the exchange of a heartbeat taken from `node`, which reported `clock`, received at `receivedAt` and
  /// answered at `repliedAt`, Unix milliseconds by the coordinator's raw clock; the monotonic clock read `elapsed`
  /// when it was received. Its reading moves the node's standing under `limits`: the estimate, once one is held;
  /// else the lower bound the heartbeat's own sent time gives. Returns the move, if any.
  package func exchanged(
    by node: String, reporting clock: HeartbeatClock, receivedAt: Int64, repliedAt: Int64,
    at elapsed: Duration, limits: ClockOffsetLimits
  ) -> ClockStandingChange? {
    let id = MetricNodeID(node)
    // The gauges are set under the lock, so a heartbeat taken at the same time cannot leave an older estimate, nor
    // one of a node `retain` just forgot.
    return nodes.withLock { nodes in
      let heard = nodes[node] != nil
      var held = nodes[node] ?? newClock(of: node, at: elapsed)
      held.seen = elapsed
      var result = clock.lastExchange.map { echo in Self.complete(echo, in: &held) }
      // A node echoes nothing only in its first heartbeat since it started.
      if clock.lastExchange == nil, held.estimator.reset() { result = .reset }
      held.answered = (clock.sentAtMilliseconds, receivedAt, repliedAt, elapsed)
      let estimate = held.estimator.estimate(at: elapsed)
      let (reading, judgedEstimate) = Self.reading(
        sentAt: clock.sentAtMilliseconds, receivedAt: receivedAt, estimate: estimate)
      let before = held.judge.standing
      let figures = ClockOffsetFigures(reading, estimate: judgedEstimate, limits: limits)
      held.figures = figures
      let moved = held.judge.judge(reading, by: limits).map { standing in
        ClockStandingChange(node: node, from: before, to: standing, figures: figures)
      }
      nodes[node] = held
      if !heard || moved != nil { exportStandings(of: nodes) }
      guard let id else { return moved }
      if let result {
        metrics.increment(
          MetricCatalog.nodeClockSamplesTotal, labels: [LabelValue(node: id), LabelValue(result)])
      }
      export(estimate, of: id)
      export(held.judge.standing, of: id)
      return moved
    }
  }

  /// Sets `node`'s standing gauge: 1 for `standing`, 0 for every other.
  private func export(_ standing: ClockStanding, of node: MetricNodeID) {
    for each in ClockStanding.allCases {
      metrics.set(
        MetricCatalog.nodeClockStanding, to: each == standing ? 1 : 0,
        labels: [LabelValue(node: node), LabelValue(each)])
    }
  }

  /// Clears `node`'s standing gauge.
  private func clearStanding(of node: MetricNodeID) {
    for each in ClockStanding.allCases {
      metrics.clear(MetricCatalog.nodeClockStanding, labels: [LabelValue(node: node), LabelValue(each)])
    }
  }

  /// Sets `node`'s gauges to `estimate`, or clears them with none.
  private func export(_ estimate: ClockOffsetEstimate?, of node: MetricNodeID) {
    if let estimate {
      metrics.set(
        MetricCatalog.nodeClockOffsetSeconds, to: estimate.offsetMilliseconds / 1_000,
        labels: [LabelValue(node: node)])
      metrics.set(
        MetricCatalog.nodeClockOffsetBoundSeconds, to: estimate.boundMilliseconds / 1_000,
        labels: [LabelValue(node: node)])
    } else {
      metrics.clear(MetricCatalog.nodeClockOffsetSeconds, labels: [LabelValue(node: node)])
      metrics.clear(MetricCatalog.nodeClockOffsetBoundSeconds, labels: [LabelValue(node: node)])
    }
  }

  /// What a heartbeat signed at `sentAt` is judged by, and the estimate when that is it: the estimate, unless the
  /// heartbeat's own one-way bound shows the node further ahead than the estimate's upper bound, which is then
  /// certainly stale, as after a step since the exchanges it holds; with none, that bound.
  private static func reading(
    sentAt: Int64, receivedAt: Int64, estimate: ClockOffsetEstimate?
  ) -> (ClockOffsetReading, ClockOffsetEstimate?) {
    let oneWay = ClockOffsetReading(sentAt: sentAt, receivedAt: receivedAt)
    guard let estimate else { return (oneWay, nil) }
    let estimated = ClockOffsetReading(estimate)
    if let highest = estimated.highestMicroseconds, oneWay.lowestMicroseconds > highest {
      return (oneWay, nil)
    }
    return (estimated, estimate)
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

  /// `node`'s latest reading's figures, nil before one.
  package func figures(of node: String) -> ClockOffsetFigures? {
    nodes.withLock { nodes in nodes[node]?.figures }
  }

  /// `node`'s standing, nil before it is heard since the coordinator started.
  package func standing(of node: String) -> ClockStanding? {
    nodes.withLock { nodes in nodes[node]?.judge.standing }
  }

  /// Whether `node` is given no new work for its clock: its standing withholds it, or it is not yet heard since the
  /// coordinator started.
  package func withholdsWork(from node: String) -> Bool { standing(of: node)?.withholdsWork ?? true }

  /// Forgets every node not in `kept`, the nodes of the current roster, and clears its gauges.
  func retain(_ kept: Set<String>) {
    nodes.withLock { nodes in
      for node in nodes.keys where !kept.contains(node) {
        if let id = MetricNodeID(node) {
          export(nil, of: id)
          clearStanding(of: id)
        }
      }
      nodes = nodes.filter { kept.contains($0.key) }
      exportStandings(of: nodes)
    }
  }

  /// Of the nodes in `alive` measured since the coordinator started, how many there are, how many stand `refused`,
  /// and the median of their latest readings, nil with none. A node `unmeasured` is not measured.
  package func tally(among alive: Set<String>) -> ClockStandingTally {
    nodes.withLock { nodes in
      let measured = nodes.filter { node, held in alive.contains(node) && held.judge.standing != .unmeasured }
        .values
      let offsets = measured.compactMap(\.figures?.offsetMilliseconds).sorted()
      return ClockStandingTally(
        measured: Int64(measured.count),
        refused: Int64(measured.filter { $0.judge.standing == .refused }.count),
        medianOffsetMilliseconds: offsets.isEmpty
          ? nil : (offsets[(offsets.count - 1) / 2] + offsets[offsets.count / 2]) / 2)
    }
  }

  /// Starts again, at `elapsed`, the time each node not yet reported has been heard `unmeasured`.
  func restartUnmeasuredTimes(at elapsed: Duration) {
    nodes.withLock { nodes in
      for (node, held) in nodes where !held.reportedUnmeasured { nodes[node]?.since = elapsed }
    }
  }

  /// The nodes in `alive` standing `unmeasured` whose latest heartbeat came more than `limit` after their
  /// time started, so one heard and then silent never counts: how many, and those not reported before, which
  /// are marked as reported, with their time as of `elapsed`.
  func leftUnmeasured(among alive: Set<String>, longerThan limit: Duration, at elapsed: Duration) -> (
    count: Int, unreported: [(node: String, duration: Duration)]
  ) {
    nodes.withLock { nodes in
      var count = 0
      var unreported: [(node: String, duration: Duration)] = []
      for (node, held) in nodes
      where alive.contains(node) && held.judge.standing == .unmeasured && held.seen - held.since > limit {
        count += 1
        guard !held.reportedUnmeasured else { continue }
        nodes[node]?.reportedUnmeasured = true
        unreported.append((node, elapsed - held.since))
      }
      return (count, unreported.sorted { $0.node < $1.node })
    }
  }

  private static func counts(of nodes: [String: NodeClock]) -> [ClockStanding: Int64] {
    nodes.values.reduce(into: [:]) { counts, held in counts[held.judge.standing, default: 0] += 1 }
  }

  /// Sets the count of nodes in each standing.
  private func exportStandings(of nodes: [String: NodeClock]) {
    let counts = Self.counts(of: nodes)
    for each in ClockStanding.allCases {
      metrics.set(
        MetricCatalog.nodeClockStandings, to: Double(counts[each] ?? 0), labels: [LabelValue(each)])
    }
  }
}

/// The alive nodes measured since the coordinator started, by ``NodeClockOffsets/tally(among:)``.
package struct ClockStandingTally: Equatable, Sendable {
  package let measured: Int64
  /// Those standing `refused`.
  package let refused: Int64
  /// The median of their latest readings, in milliseconds; nil with none.
  package let medianOffsetMilliseconds: Int64?
}

/// A node's standing moved by a heartbeat's reading, judged by `limits`, with the estimate held then, if any.
package struct ClockStandingChange: Equatable, Sendable {
  package let node: String
  package let from: ClockStanding
  package let to: ClockStanding
  package let figures: ClockOffsetFigures
}

/// The coordinator's latest reading of a node's clock less its own, and the refuse limit it was judged by, as a
/// refusal for it carries.
public struct ClockOffsetFigures: Equatable, Sendable {
  /// The estimate, rounded to the millisecond; with no bound, the offset is more than this, rounded down.
  public let offsetMilliseconds: Int64
  /// How far the offset can be from the estimate, rounded up; nil for a reading that bounds it from below only.
  public let boundMilliseconds: Int64?
  public let refuseMilliseconds: Int64

  package init(_ reading: ClockOffsetReading, estimate: ClockOffsetEstimate?, limits: ClockOffsetLimits) {
    if let estimate {
      offsetMilliseconds = Int64(estimate.offsetMilliseconds.rounded())
      boundMilliseconds = Int64(estimate.boundMilliseconds.rounded(.up))
    } else {
      offsetMilliseconds = Int64((Double(reading.lowestMicroseconds) / 1_000).rounded(.down))
      boundMilliseconds = nil
    }
    refuseMilliseconds = limits.refuseMilliseconds
  }
}
