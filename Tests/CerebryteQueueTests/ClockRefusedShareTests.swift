import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// When most of the alive nodes the coordinator has measured stand `refused` at once, its own clock is the likelier
// one out of step: that is raised once per crossing, and changes nothing of how a node is judged (docs/spec/time.md,
// "Limits"). These drive the queue's measure directly, as the API does after each heartbeat.

private let start = Fleet.start * 1_000

/// Limits moving a standing at each reading, the share alert past `percent` of at least `minimumNodes`.
private func settings(percent: Int64 = 50, minimumNodes: Int64 = 2) -> ClockOffsetLimitSettings {
  var settings = ClockOffsetLimitSettings()
  settings.samples = 1
  settings.refusedSharePercent = percent
  settings.refusedShareMinimumNodes = minimumNodes
  return settings
}

/// Carries out `moved`, as the API does after the heartbeat that made it.
private func carry(_ moved: ClockStandingChange?, _ harness: Harness) async {
  if let moved { await harness.queue.clockStandingChanged(moved) }
}

/// `node`, alive, measured `ahead` milliseconds past the coordinator's clock: a heartbeat taken, then two that carry
/// their own time, the second echoing the first's answer, which completes an exchange.
private func measure(_ harness: Harness, _ node: String, ahead: Int64, heartbeat: Bool = true) async throws {
  if heartbeat { try await harness.heartbeat(node) }
  var echo: HeartbeatExchange?
  for _ in 0..<2 {
    let now = Int64(harness.fleet.clock.now().timeIntervalSince1970 * 1_000)
    let sentAt = now + ahead
    let moved = harness.queue.clockOffsets.exchanged(
      by: node,
      reporting: HeartbeatClock(
        state: .ok, highWater: Fleet.start, sentAtMilliseconds: sentAt, lastExchange: echo),
      issuedAt: wholeSeconds(milliseconds: sentAt), receivedAt: now + 5, repliedAt: now + 6,
      at: .milliseconds(now + 5 - start), limits: harness.queue.clockOffsetLimits.limits(vaultNode: false))
    await carry(moved, harness)
    echo = HeartbeatExchange(sentAtMilliseconds: sentAt, receivedAtMilliseconds: now + 6 + ahead + 10)
  }
}

/// `node`, alive, judged only by its header's second, `ahead` seconds past the coordinator's clock, as an older
/// worker is.
private func judgeByHeader(_ harness: Harness, _ node: String, ahead: Int64) async throws {
  try await harness.heartbeat(node)
  let now = Int64(harness.fleet.clock.now().timeIntervalSince1970 * 1_000)
  let moved = harness.queue.clockOffsets.exchanged(
    by: node, reporting: nil, issuedAt: now / 1_000 + ahead, receivedAt: now, repliedAt: now,
    at: .milliseconds(now - start), limits: harness.queue.clockOffsetLimits.limits(vaultNode: false))
  await carry(moved, harness)
}

/// Each refused-share alert raised, as its counts and median offset.
private func raised(_ harness: Harness) -> [(refused: Int64, measured: Int64, median: Int64?)] {
  harness.alerts.everything.compactMap {
    if case .clockOffsetRefusedShare(let refused, let measured, let median) = $0 {
      (refused, measured, median)
    } else {
      nil
    }
  }
}

private func cleared(_ harness: Harness) -> [QueueNotice] {
  harness.notices.all.filter {
    if case .clockOffsetRefusedShareCleared = $0 { true } else { false }
  }
}

private func firing(_ harness: Harness) -> Double? {
  harness.queue.metrics.value(MetricCatalogue.nodeClockRefusedShareFiring)
}

private let nodes = [Fleet.mac, Fleet.otherMac, Fleet.linux, Fleet.vault]

/// More than half must be refused: one of two and two of four are half, and raise nothing; two of three do, with the
/// counts and the median offset of the nodes counted. The nodes refused are measured last, so no share on the way
/// passes the threshold first.
@Test(.timeLimit(.minutes(1)), arguments: [(1, 2, false), (2, 4, false), (2, 3, true)] as [(Int, Int, Bool)])
func theRefusedShareIsRaisedOnlyPastItsThreshold(refused: Int, measured: Int, raises: Bool) async throws {
  let harness = try Harness(clockOffsetLimits: settings())
  for (index, node) in nodes.prefix(measured).enumerated() {
    try await measure(harness, node, ahead: index >= measured - refused ? 6_000 : 0)
  }
  #expect(
    nodes.prefix(measured).filter { harness.queue.clockOffsets.standing(of: $0) == .refused }.count == refused
  )
  let alerts = raised(harness)
  #expect(alerts.count == (raises ? 1 : 0))
  if let alert = alerts.first {
    #expect(alert.refused == 2)
    #expect(alert.measured == 3)
    #expect(alert.median.map { abs($0 - 6_000) <= 15 } == true)
  }
}

/// One node alone tells nothing of the coordinator's clock: two refused raise the share alert only once the minimum
/// is two.
@Test(.timeLimit(.minutes(1)), arguments: [(3, false), (2, true)] as [(Int64, Bool)])
func theRefusedShareNeedsItsMinimumOfMeasuredNodes(minimumNodes: Int64, raises: Bool) async throws {
  let harness = try Harness(clockOffsetLimits: settings(minimumNodes: minimumNodes))
  try await measure(harness, Fleet.mac, ahead: 6_000)
  try await measure(harness, Fleet.otherMac, ahead: 6_000)
  #expect(raised(harness).count == (raises ? 1 : 0))
}

/// A node not yet measured since the coordinator started counts neither way, nor one judged only by its header's
/// second, which is never measured: one refused of two measured is half, whatever else is refused. The standings
/// gauge counts every node heard.
@Test(.timeLimit(.minutes(1))) func nodesNotMeasuredAreLeftOutOfTheRefusedShare() async throws {
  let harness = try Harness(clockOffsetLimits: settings())
  harness.queue.clockOffsets.heard(
    Fleet.vault,
    reporting: HeartbeatClock(
      state: .ok, highWater: Fleet.start, sentAtMilliseconds: start, lastExchange: nil))
  #expect(harness.queue.clockOffsets.standing(of: Fleet.vault) == .unmeasured)
  try await judgeByHeader(harness, Fleet.linux, ahead: 6)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.linux) == .refused)
  try await measure(harness, Fleet.otherMac, ahead: 0)
  try await measure(harness, Fleet.mac, ahead: 6_000)
  #expect(raised(harness).isEmpty)
  let metrics = harness.queue.metrics
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "unmeasured"]) == 1)
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "ok"]) == 1)
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "warning"]) == 0)
  #expect(metrics.value(MetricCatalogue.nodeClockStandings, ["standing": "refused"]) == 2)

  // A third measured and refused makes two of three: the header-judged node is still left out, of the median too.
  try await measure(harness, Fleet.vault, ahead: 6_000)
  let alerts = raised(harness)
  #expect(alerts.count == 1)
  #expect(alerts.first?.refused == 2)
  #expect(alerts.first?.measured == 3)
  #expect(alerts.first?.median.map { abs($0 - 6_000) <= 15 } == true)
}

/// Only alive nodes count: a refused node switched off no longer holds the alert up, and the sweep clears it; ok
/// nodes gone silent no longer keep the share below the threshold, and the sweep raises it.
@Test(.timeLimit(.minutes(1))) func onlyAliveNodesCountInTheRefusedShare() async throws {
  let switchedOff = try Harness(clockOffsetLimits: settings())
  try await measure(switchedOff, Fleet.mac, ahead: 6_000)
  try await measure(switchedOff, Fleet.otherMac, ahead: 6_000)
  try await measure(switchedOff, Fleet.linux, ahead: 0)
  #expect(raised(switchedOff).count == 1)
  switchedOff.clock.advance(by: 61)
  try await switchedOff.heartbeat(Fleet.otherMac)
  try await switchedOff.heartbeat(Fleet.linux)
  try await switchedOff.queue.sweep()
  #expect(cleared(switchedOff) == [.clockOffsetRefusedShareCleared(refused: 1, measured: 2)])

  let silent = try Harness(clockOffsetLimits: settings())
  try await measure(silent, Fleet.linux, ahead: 0)
  try await measure(silent, Fleet.vault, ahead: 0)
  try await measure(silent, Fleet.mac, ahead: 6_000)
  try await measure(silent, Fleet.otherMac, ahead: 6_000)
  #expect(raised(silent).isEmpty)
  silent.clock.advance(by: 61)
  try await silent.heartbeat(Fleet.mac)
  try await silent.heartbeat(Fleet.otherMac)
  try await silent.queue.sweep()
  #expect(raised(silent).map(\.measured) == [2])
}

/// Stores `node`'s liveness, as heartbeats and the sweep leave it.
private func setLiveness(_ harness: Harness, _ node: String, _ liveness: Liveness) async throws {
  let now = harness.fleet.clock.unixSeconds
  try await harness.queue.write { connection in
    try connection.saveNode(
      NodeRow(
        nodeID: node, lastHeartbeatIssuedAt: now, lastHeartbeatReceivedAt: now,
        capacity: Fleet.defaultCapacity,
        liveness: liveness))
  }
}

/// The sweep checks the share even with no roster held, by the nodes heard and their liveness: a refused node gone
/// silent is no longer counted, and the alert clears.
@Test(.timeLimit(.minutes(1))) func theSweepChecksTheRefusedShareWithNoRosterHeld() async throws {
  let harness = try Harness(
    roster: RosterHolder(fleet: try Fleet().fleetTrust), clockOffsetLimits: settings())
  for node in [Fleet.linux, Fleet.mac, Fleet.otherMac] { try await setLiveness(harness, node, .alive) }
  try await measure(harness, Fleet.linux, ahead: 0, heartbeat: false)
  try await measure(harness, Fleet.mac, ahead: 6_000, heartbeat: false)
  try await measure(harness, Fleet.otherMac, ahead: 6_000, heartbeat: false)
  #expect(raised(harness).count == 1)
  try await setLiveness(harness, Fleet.mac, .suspect)
  try await harness.queue.sweep()
  #expect(cleared(harness) == [.clockOffsetRefusedShareCleared(refused: 1, measured: 2)])
  #expect(firing(harness) == 0)
}

/// A standing that moves while the nodes' liveness cannot be read leaves the share unchecked and says so, the alert
/// and `node_clock_refused_share_firing` as they were, rather than counting nodes that may not be alive.
@Test(.timeLimit(.minutes(1))) func aShareWhoseLivenessCannotBeReadIsLeftAsItWas() async throws {
  let harness = try Harness(clockOffsetLimits: settings())
  for node in [Fleet.linux, Fleet.mac, Fleet.otherMac] { try await setLiveness(harness, node, .alive) }
  try await measure(harness, Fleet.linux, ahead: 0, heartbeat: false)
  try await measure(harness, Fleet.mac, ahead: 6_000, heartbeat: false)
  try harness.database.withConnection {
    try $0.run("ALTER TABLE nodes RENAME COLUMN liveness TO liveness_unreadable")
  }
  try await measure(harness, Fleet.otherMac, ahead: 6_000, heartbeat: false)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.otherMac) == .refused)
  #expect(raised(harness).isEmpty)
  #expect(firing(harness) == 0)
  #expect(
    harness.notices.all.contains {
      if case .metricsRefreshFailed(let reason) = $0 { reason == "store_unavailable" } else { false }
    })
}

/// Raised once on crossing, not again while the share stays past the threshold, cleared once it falls back, and
/// raised again at the next crossing; `node_clock_refused_share_firing` is 1 from the raise to the clear, 0 otherwise,
/// from the start. Nothing of it changes a standing.
@Test(.timeLimit(.minutes(1))) func theRefusedShareIsRaisedOncePerCrossingAndCleared() async throws {
  let harness = try Harness(clockOffsetLimits: settings())
  #expect(firing(harness) == 0)
  try await measure(harness, Fleet.otherMac, ahead: 0)
  try await measure(harness, Fleet.linux, ahead: 0)
  try await measure(harness, Fleet.mac, ahead: 6_000)
  #expect(raised(harness).isEmpty)
  try await measure(harness, Fleet.otherMac, ahead: 6_000)
  #expect(raised(harness).count == 1)
  #expect(firing(harness) == 1)
  try await measure(harness, Fleet.linux, ahead: 6_000)
  try await harness.queue.sweep()
  try await harness.queue.sweep()
  #expect(raised(harness).count == 1)
  #expect(firing(harness) == 1)
  #expect(cleared(harness).isEmpty)

  try await measure(harness, Fleet.mac, ahead: 0)
  #expect(cleared(harness).isEmpty)
  try await measure(harness, Fleet.otherMac, ahead: 0)
  #expect(cleared(harness) == [.clockOffsetRefusedShareCleared(refused: 1, measured: 3)])
  #expect(firing(harness) == 0)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.linux) == .refused)

  try await measure(harness, Fleet.mac, ahead: 6_000)
  #expect(raised(harness).count == 2)
  #expect(firing(harness) == 1)
}
