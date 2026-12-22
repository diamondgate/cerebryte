import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteTestSupport
import Testing

@testable import CerebryteQueue

// The coordinator measures each node's clock from its heartbeat exchanges (docs/spec/time.md, "Measurement"): it
// holds the times of its last answer to the node, and a heartbeat that echoes them completes the exchange.

private let start = Fleet.start * 1_000

/// A heartbeat's clock signed at `sentAt`, echoing `echo` as its last exchange.
private func clock(sentAt: Int64?, echo: HeartbeatExchange? = nil) -> HeartbeatClock {
  HeartbeatClock(state: .ok, highWater: Fleet.start, sentAtMilliseconds: sentAt, lastExchange: echo)
}

private func samples(_ metrics: MetricRegistry, _ result: String) -> Double? {
  metrics.value(MetricCatalogue.nodeClockSamplesTotal, ["node": Fleet.mac, "result": result])
}

/// A node 2 s ahead, 10 ms each way from the coordinator, which held its heartbeat 3 ms: the echo of the exchange
/// gives the offset within 11 ms, which the coordinator exports in seconds.
@Test(.timeLimit(.minutes(1))) func anEchoOfTheLastAnswerCompletesTheExchange() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  offsets.exchanged(
    by: Fleet.mac, reporting: clock(sentAt: start + 2_000), receivedAt: start + 10, repliedAt: start + 13)
  #expect(offsets.estimate(of: Fleet.mac) == nil)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetSeconds, ["node": Fleet.mac]) == nil)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 17_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start + 2_000, receivedAtMilliseconds: start + 2_023)),
    receivedAt: start + 15_010, repliedAt: start + 15_013)
  let estimate = try #require(offsets.estimate(of: Fleet.mac))
  #expect(estimate.lowest == 1_989)
  #expect(estimate.highest == 2_011)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetSeconds, ["node": Fleet.mac]) == 2)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetBoundSeconds, ["node": Fleet.mac]) == 0.011)
  #expect(samples(metrics, "taken") == 1)
}

/// An echo of an answer the coordinator does not hold, lost on the way or given before a restart, completes
/// nothing and is counted; so is an exchange no offset fits, which leaves the estimate as it was.
@Test(.timeLimit(.minutes(1))) func anEchoOfNoAnswerHeldOrOfAnImpossibleExchangeChangesNothing() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start,
      echo: HeartbeatExchange(sentAtMilliseconds: start - 15_000, receivedAtMilliseconds: start)),
    receivedAt: start, repliedAt: start + 1)
  #expect(samples(metrics, "unmatched") == 1)
  #expect(offsets.estimate(of: Fleet.mac) == nil)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 15_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start, receivedAtMilliseconds: start + 20)),
    receivedAt: start + 15_000, repliedAt: start + 15_001)
  #expect(samples(metrics, "taken") == 1)
  let before = try #require(offsets.estimate(of: Fleet.mac))
  // The coordinator held this one 40 ms, longer than the node says it waited for the answer.
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 30_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start + 15_000, receivedAtMilliseconds: start + 15_020)),
    receivedAt: start + 30_000, repliedAt: start + 30_040)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 45_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start + 30_000, receivedAtMilliseconds: start + 30_010)),
    receivedAt: start + 45_000, repliedAt: start + 45_001)
  #expect(samples(metrics, "discarded") == 1)
  #expect(offsets.estimate(of: Fleet.mac) == before)
}

/// A heartbeat refused `roster_changed` is not held; sent again and taken, its answer is, and if that answer is
/// lost, the node echoes the last answer it got to a heartbeat taken: that completes nothing, rather than an
/// exchange from the times of two answers.
@Test(.timeLimit(.minutes(1))) func anEchoAfterALostAnswerToAHeartbeatSentAgainIsUnmatched() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  exchange(offsets, sentAt: start)
  exchange(offsets, sentAt: start + 15_000, echoing: start)
  // Heartbeat start + 30 000 was refused, answered at start + 30 005; sent again 820 ms later, it is taken and its
  // answer lost. The node echoes the last answer it got to one taken, start + 15 000's.
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 30_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start + 15_000, receivedAtMilliseconds: start + 15_020)),
    receivedAt: start + 30_825, repliedAt: start + 30_826)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 45_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start + 15_000, receivedAtMilliseconds: start + 15_020)),
    receivedAt: start + 45_005, repliedAt: start + 45_006)
  #expect(samples(metrics, "unmatched") == 1)
  #expect(samples(metrics, "taken") == 2)
  #expect(offsets.estimate(of: Fleet.mac)?.lowest == -6)
}

/// A heartbeat without the time it was signed at, from a node that does not measure, leaves the last answer held,
/// and a heartbeat without a clock at all is no exchange. Each is counted as `unmeasured`, so a node that does not
/// measure is told from one not heard from.
@Test(.timeLimit(.minutes(1))) func aHeartbeatThatDoesNotMeasureLeavesTheAnswerHeld() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  offsets.exchanged(by: Fleet.mac, reporting: clock(sentAt: start), receivedAt: start, repliedAt: start)
  offsets.exchanged(
    by: Fleet.mac, reporting: clock(sentAt: nil), receivedAt: start + 1_000, repliedAt: start + 1_000)
  offsets.exchanged(by: Fleet.mac, reporting: nil, receivedAt: start + 2_000, repliedAt: start + 2_000)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 3_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start, receivedAtMilliseconds: start + 4)),
    receivedAt: start + 3_000, repliedAt: start + 3_000)
  #expect(samples(metrics, "unmeasured") == 2)
  #expect(samples(metrics, "taken") == 1)
  #expect(offsets.estimate(of: Fleet.mac) != nil)
}

/// One exchange of a heartbeat signed at `sentAt` and answered `wait` later, the coordinator's clock `behind` the
/// node's: the heartbeat that leaves the answer, then the next one that echoes it.
private func exchange(
  _ offsets: NodeClockOffsets, sentAt: Int64, behind: Int64 = 0, wait: Int64 = 20,
  echoing earlier: Int64? = nil
) {
  let echo = earlier.map { HeartbeatExchange(sentAtMilliseconds: $0, receivedAtMilliseconds: $0 + wait) }
  offsets.exchanged(
    by: Fleet.mac, reporting: clock(sentAt: sentAt, echo: echo), receivedAt: sentAt - behind + 5,
    repliedAt: sentAt - behind + 6)
}

/// An exchange whose bounds share no offset with the estimate's shows the node's clock, or the coordinator's,
/// stepped: the estimate starts again from it alone, counted as `reset`.
@Test(.timeLimit(.minutes(1))) func anExchangeThatSharesNoOffsetWithTheEstimateStartsItAgain() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  exchange(offsets, sentAt: start)
  exchange(offsets, sentAt: start + 15_000, echoing: start)
  #expect(samples(metrics, "taken") == 1)
  // Answered 3 s behind: the node's clock stepped 3 s ahead after it was answered.
  exchange(offsets, sentAt: start + 30_000, behind: 3_000, echoing: start + 15_000)
  exchange(offsets, sentAt: start + 45_000, behind: 3_000, echoing: start + 30_000)
  #expect(samples(metrics, "reset") == 1)
  #expect(samples(metrics, "taken") == 2)
  let estimate = try #require(offsets.estimate(of: Fleet.mac))
  #expect(estimate.lowest == 2_994)
  #expect(estimate.highest == 3_015)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetSeconds, ["node": Fleet.mac]) == 3.0045)
}

/// Of the latest exchanges, as many as the window, the estimate is the narrowest.
@Test(.timeLimit(.minutes(1))) func theEstimateIsTheNarrowestOfTheWindow() throws {
  let offsets = NodeClockOffsets(window: 2, metrics: .forTests())
  exchange(offsets, sentAt: start)
  var sentAt = start
  for wait: Int64 in [4, 40, 60] {
    exchange(offsets, sentAt: sentAt + 15_000, wait: wait, echoing: sentAt)
    sentAt += 15_000
  }
  #expect(offsets.estimate(of: Fleet.mac)?.roundTripMilliseconds == 39)
}

/// A heartbeat that says when it was signed but echoes nothing comes from a node that has just started, or whose
/// clock stepped: its estimate starts again, counted as `reset` when there was one, and its gauges go.
@Test(.timeLimit(.minutes(1))) func aHeartbeatThatEchoesNothingStartsTheEstimateAgain() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  exchange(offsets, sentAt: start)
  exchange(offsets, sentAt: start + 15_000, echoing: start)
  #expect(offsets.estimate(of: Fleet.mac) != nil)
  exchange(offsets, sentAt: start + 30_000)
  #expect(offsets.estimate(of: Fleet.mac) == nil)
  #expect(samples(metrics, "reset") == 1)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetSeconds, ["node": Fleet.mac]) == nil)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetBoundSeconds, ["node": Fleet.mac]) == nil)
  // Nothing held, nothing to count; the answer it got is still the one the next heartbeat completes.
  exchange(offsets, sentAt: start + 45_000)
  #expect(samples(metrics, "reset") == 1)
  exchange(offsets, sentAt: start + 60_000, echoing: start + 45_000)
  #expect(offsets.estimate(of: Fleet.mac) != nil)
}

/// A node no longer in the roster is forgotten, its series with it.
@Test(.timeLimit(.minutes(1))) func aNodeLeftOutIsForgotten() throws {
  let metrics = MetricRegistry.forTests()
  let offsets = NodeClockOffsets(window: 8, metrics: metrics)
  offsets.exchanged(by: Fleet.mac, reporting: clock(sentAt: start), receivedAt: start, repliedAt: start)
  offsets.exchanged(
    by: Fleet.mac,
    reporting: clock(
      sentAt: start + 15_000,
      echo: HeartbeatExchange(sentAtMilliseconds: start, receivedAtMilliseconds: start + 4)),
    receivedAt: start + 15_000, repliedAt: start + 15_000)
  offsets.retain([Fleet.otherMac])
  #expect(offsets.estimate(of: Fleet.mac) == nil)
  // Its gauges go with it, under the same lock, whatever the registry's own pruning does meanwhile.
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetSeconds, ["node": Fleet.mac]) == nil)
  #expect(metrics.value(MetricCatalogue.nodeClockOffsetBoundSeconds, ["node": Fleet.mac]) == nil)
}

/// The queue measures with the window it is given, taken within the setting's range.
@Test(.timeLimit(.minutes(1))) func theQueueMeasuresWithItsWindow() throws {
  #expect(JobQueue.clockOffsetWindowRange == 1...32)
  #expect(JobQueue.defaultClockOffsetWindow == 8)
  let harness = try Harness(clockOffsetWindow: 3)
  #expect(harness.queue.clockOffsets.window == 3)
  #expect(try Harness(clockOffsetWindow: 0).queue.clockOffsets.window == 1)
  #expect(try Harness(clockOffsetWindow: 33).queue.clockOffsets.window == 32)
}
