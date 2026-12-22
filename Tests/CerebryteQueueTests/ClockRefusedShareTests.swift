import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// When most of the nodes the coordinator has measured stand `refused` at once, its own clock is the likelier one out
// of step: that is raised once per crossing, and changes nothing of how a node is judged (docs/spec/time.md,
// "Limits"). These drive the queue's measure directly, as the API does after each heartbeat.

private let start = Fleet.start * 1_000

/// Limits moving a standing at each reading, the share alert at `percent` of at least `minimumNodes`.
private func settings(percent: Int64 = 50, minimumNodes: Int64 = 2) -> ClockOffsetLimitSettings {
  var settings = ClockOffsetLimitSettings()
  settings.samples = 1
  settings.refusedSharePercent = percent
  settings.refusedShareMinimumNodes = minimumNodes
  return settings
}

/// A heartbeat from `node` with no time of its own, signed `ahead` seconds past the coordinator's clock, its move
/// carried out as the API does.
private func heartbeat(_ harness: Harness, _ node: String, ahead: Int64) async {
  let now = Int64(harness.fleet.clock.now().timeIntervalSince1970 * 1_000)
  if let moved = harness.queue.clockOffsets.exchanged(
    by: node, reporting: nil, issuedAt: now / 1_000 + ahead, receivedAt: now, repliedAt: now,
    at: .milliseconds(now - start), limits: harness.queue.clockOffsetLimits.limits(vaultNode: false))
  {
    await harness.queue.clockStandingChanged(moved)
  }
}

private func raised(_ harness: Harness) -> [QueueAlert] {
  harness.alerts.everything.filter {
    if case .clockOffsetRefusedShare = $0 { true } else { false }
  }
}

private func cleared(_ harness: Harness) -> [QueueNotice] {
  harness.notices.all.filter {
    if case .clockOffsetRefusedShareCleared = $0 { true } else { false }
  }
}

/// One node of two refused is half of them: raised at a 50 % threshold, with the counts and the median offset, and
/// not at 51 %.
@Test(.timeLimit(.minutes(1)), arguments: [(50, true), (51, false)] as [(Int64, Bool)])
func theRefusedShareIsRaisedAtItsThresholdAndNotBelow(percent: Int64, raises: Bool) async throws {
  let harness = try Harness(clockOffsetLimits: settings(percent: percent))
  await heartbeat(harness, Fleet.otherMac, ahead: 0)
  await heartbeat(harness, Fleet.mac, ahead: 6)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == .refused)
  let expected: [QueueAlert] =
    raises ? [.clockOffsetRefusedShare(refused: 1, measured: 2, medianOffsetMilliseconds: 2_999)] : []
  #expect(raised(harness) == expected)
}

/// One node alone tells nothing of the coordinator's clock: refused, it raises the share alert only once the
/// minimum is one.
@Test(.timeLimit(.minutes(1)), arguments: [(2, false), (1, true)] as [(Int64, Bool)])
func theRefusedShareNeedsItsMinimumOfMeasuredNodes(minimumNodes: Int64, raises: Bool) async throws {
  let harness = try Harness(clockOffsetLimits: settings(minimumNodes: minimumNodes))
  await heartbeat(harness, Fleet.mac, ahead: 6)
  #expect(raised(harness).count == (raises ? 1 : 0))
}

/// A node not yet measured since the coordinator started counts neither way: one refused of two measured is half,
/// whatever else has been heard.
@Test(.timeLimit(.minutes(1))) func nodesNotYetMeasuredAreLeftOutOfTheRefusedShare() async throws {
  let harness = try Harness(clockOffsetLimits: settings(percent: 50, minimumNodes: 3))
  harness.queue.clockOffsets.heard(
    Fleet.linux,
    reporting: HeartbeatClock(
      state: .ok, highWater: Fleet.start, sentAtMilliseconds: start, lastExchange: nil))
  #expect(harness.queue.clockOffsets.standing(of: Fleet.linux) == .unmeasured)
  await heartbeat(harness, Fleet.otherMac, ahead: 0)
  await heartbeat(harness, Fleet.mac, ahead: 6)
  #expect(raised(harness).isEmpty)
  let metrics = harness.queue.metrics
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "unmeasured"]) == 1)
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "ok"]) == 1)
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "warning"]) == 0)
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "refused"]) == 1)

  let counting = try Harness(clockOffsetLimits: settings(percent: 50, minimumNodes: 2))
  counting.queue.clockOffsets.heard(
    Fleet.linux,
    reporting: HeartbeatClock(
      state: .ok, highWater: Fleet.start, sentAtMilliseconds: start, lastExchange: nil))
  await heartbeat(counting, Fleet.otherMac, ahead: 0)
  await heartbeat(counting, Fleet.mac, ahead: 6)
  #expect(
    raised(counting) == [.clockOffsetRefusedShare(refused: 1, measured: 2, medianOffsetMilliseconds: 2_999)])
}

/// Raised once on crossing, not again while the share stays over the threshold, cleared once it falls below, and
/// raised again at the next crossing. Nothing of it changes a standing.
@Test(.timeLimit(.minutes(1))) func theRefusedShareIsRaisedOncePerCrossingAndCleared() async throws {
  let harness = try Harness(clockOffsetLimits: settings(percent: 50))
  await heartbeat(harness, Fleet.otherMac, ahead: 0)
  await heartbeat(harness, Fleet.linux, ahead: 0)
  await heartbeat(harness, Fleet.mac, ahead: 6)
  #expect(raised(harness).isEmpty)
  await heartbeat(harness, Fleet.otherMac, ahead: 6)
  #expect(raised(harness).count == 1)
  await heartbeat(harness, Fleet.mac, ahead: 6)
  await heartbeat(harness, Fleet.linux, ahead: 6)
  #expect(raised(harness).count == 1)
  #expect(cleared(harness).isEmpty)

  await heartbeat(harness, Fleet.mac, ahead: 0)
  #expect(cleared(harness).isEmpty)
  await heartbeat(harness, Fleet.otherMac, ahead: 0)
  #expect(cleared(harness) == [.clockOffsetRefusedShareCleared(refused: 1, measured: 3)])
  #expect(harness.queue.clockOffsets.standing(of: Fleet.linux) == .refused)

  await heartbeat(harness, Fleet.mac, ahead: 6)
  #expect(raised(harness).count == 2)
}
