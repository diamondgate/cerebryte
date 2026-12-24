import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A node that is alive and heartbeating but that no exchange has measured is offered no work and says nothing about
// it, so past a configured time it is logged once, and `clock_unmeasured_nodes` stands while any such node does
// (docs/operations.md, "Clock offset limits").

/// A heartbeat whose exchange never completes, as when a reply loses its `clock`, so the node echoes nothing; then
/// the sweep, as the coordinator's sweep service runs it.
private func unmeasuredRound(_ harness: Harness, _ node: String = Fleet.mac) async throws {
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(by: node))
  let now = Int64(harness.clock.now().timeIntervalSince1970 * 1_000)
  let moved = harness.queue.clockOffsets.exchanged(
    by: node, reporting: HeartbeatClock(state: .ok, highWater: Fleet.start, sentAtMilliseconds: now),
    receivedAt: now, repliedAt: now, at: .milliseconds(now - Fleet.start * 1_000),
    limits: harness.queue.clockOffsetLimits.limits(vaultNode: false))
  if let moved { await harness.queue.clockStandingChanged(moved) }
  try await harness.queue.sweep()
}

/// `seconds` of rounds, one a heartbeat interval.
private func rounds(_ harness: Harness, _ nodes: [String] = [Fleet.mac], seconds: Int64) async throws {
  for _ in 0..<(seconds / JobObjects.heartbeatInterval) {
    harness.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    for node in nodes { try await unmeasuredRound(harness, node) }
  }
}

private func logged(_ harness: Harness) -> [QueueNotice] {
  harness.notices.all.filter { if case .nodeClockUnmeasured = $0 { true } else { false } }
}

private func cleared(_ harness: Harness) -> Int {
  harness.notices.all.filter { $0 == .clockUnmeasuredNodesCleared }.count
}

private func raised(_ harness: Harness) -> [QueueAlert] {
  harness.alerts.everything.filter { if case .clockUnmeasuredNodes = $0 { true } else { false } }
}

private func firing(_ harness: Harness) -> Double? {
  harness.queue.metrics.value(MetricCatalog.nodeClockUnmeasuredFiring)
}

private func overdue(_ harness: Harness) -> Double? {
  harness.queue.metrics.value(MetricCatalog.nodeClockUnmeasuredNodes)
}

@Test(.timeLimit(.minutes(1))) func theDefaultIsFourHeartbeatIntervals() {
  #expect(JobQueue.defaultClockUnmeasuredAfter == 4 * JobObjects.heartbeatInterval)
  #expect(JobQueue.clockUnmeasuredAfterRange == 30...3_600)
}

/// Nothing up to the time set; past it one line and one raise, however many heartbeats follow; both clear as soon
/// as the node is measured, with no sweep between.
@Test(.timeLimit(.minutes(1))) func aNodeLeftUnmeasuredIsLoggedOnceAndAlertedUntilMeasured() async throws {
  let harness = try Harness()
  #expect(firing(harness) == 0)
  #expect(overdue(harness) == 0)
  try await unmeasuredRound(harness)
  try await rounds(harness, seconds: 60)
  #expect(logged(harness).isEmpty)
  #expect(raised(harness).isEmpty)
  #expect(firing(harness) == 0)

  try await rounds(harness, seconds: 15)
  #expect(logged(harness) == [.nodeClockUnmeasured(node: Fleet.mac, unmeasuredSeconds: 75, afterSeconds: 60)])
  #expect(raised(harness) == [.clockUnmeasuredNodes(nodes: 1)])
  #expect(firing(harness) == 1)
  #expect(overdue(harness) == 1)

  try await rounds(harness, seconds: 300)
  #expect(logged(harness).count == 1)
  #expect(raised(harness).count == 1)
  #expect(cleared(harness) == 0)

  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == .ok)
  #expect(firing(harness) == 0)
  #expect(overdue(harness) == 0)
  #expect(cleared(harness) == 1)
  try await harness.queue.sweep()
  #expect(cleared(harness) == 1)
  #expect(logged(harness).count == 1)
}

@Test(.timeLimit(.minutes(1)), arguments: [(30, 45), (120, 135)] as [(Int64, Int64)])
func theTimeSetIsTheOneApplied(after: Int64, firstPast: Int64) async throws {
  let harness = try Harness(clockUnmeasuredAfter: after)
  try await unmeasuredRound(harness)
  try await rounds(harness, seconds: after)
  #expect(logged(harness).isEmpty)
  try await rounds(harness, seconds: 15)
  #expect(
    logged(harness) == [
      .nodeClockUnmeasured(node: Fleet.mac, unmeasuredSeconds: firstPast, afterSeconds: after)
    ])
}

@Test(.timeLimit(.minutes(1))) func aNodeMeasuredInTimeIsNeverLogged() async throws {
  let harness = try Harness()
  try await unmeasuredRound(harness)
  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  for _ in 0..<10 {
    harness.clock.advance(by: 15)
    try await harness.heartbeat()
    try await harness.queue.sweep()
  }
  #expect(logged(harness).isEmpty)
  #expect(raised(harness).isEmpty)
  #expect(firing(harness) == 0)
}

/// Each node is logged once; the alert is raised once for them all, and stands until the last is measured.
@Test(.timeLimit(.minutes(1))) func theAlertStandsWhileAnyNodeIsLeftUnmeasured() async throws {
  let harness = try Harness()
  let both = [Fleet.mac, Fleet.linux]
  for node in both { try await unmeasuredRound(harness, node) }
  try await rounds(harness, both, seconds: 90)
  #expect(logged(harness).count == 2)
  #expect(raised(harness).count == 1)
  #expect(overdue(harness) == 2)
  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  #expect(overdue(harness) == 1)
  #expect(firing(harness) == 1)
  #expect(cleared(harness) == 0)
  await harness.queue.completeClockExchange(of: Fleet.linux, agreeingWith: harness.clock)
  #expect(firing(harness) == 0)
  #expect(cleared(harness) == 1)
}

/// A node gone silent is not alive, so it holds no alert up; back and still unmeasured it does again, without a
/// second line, being the same stretch without a measurement.
@Test(.timeLimit(.minutes(1))) func onlyAnAliveNodeCounts() async throws {
  let harness = try Harness()
  try await unmeasuredRound(harness)
  try await rounds(harness, seconds: 75)
  #expect(firing(harness) == 1)
  try await harness.sweep(after: 61)
  #expect(firing(harness) == 0)
  #expect(overdue(harness) == 0)
  #expect(cleared(harness) == 1)
  try await unmeasuredRound(harness)
  #expect(firing(harness) == 1)
  #expect(raised(harness).count == 2)
  #expect(logged(harness).count == 1)

  let gone = try Harness()
  try await unmeasuredRound(gone)
  try await gone.sweep(after: 300)
  #expect(logged(gone).isEmpty)
  #expect(firing(gone) == 0)
}

/// A node forgotten, as one that left the roster, or any after the coordinator restarts, starts a new stretch: it
/// is timed from when it is next heard, and logged again.
@Test(.timeLimit(.minutes(1))) func aNodeForgottenAndHeardAgainIsTimedAndLoggedAfresh() async throws {
  let harness = try Harness()
  try await unmeasuredRound(harness)
  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  harness.queue.clockOffsets.retain([])
  harness.clock.advance(by: 15)
  try await unmeasuredRound(harness)
  try await rounds(harness, seconds: 60)
  #expect(logged(harness).isEmpty)
  try await rounds(harness, seconds: 15)
  #expect(logged(harness).count == 1)
  harness.queue.clockOffsets.retain([])
  try await harness.queue.sweep()
  harness.clock.advance(by: 15)
  try await unmeasuredRound(harness)
  try await rounds(harness, seconds: 75)
  #expect(logged(harness).count == 2)
}
