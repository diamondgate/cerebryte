import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteQueue

// A node that is alive and heartbeating but that no exchange has measured is offered no work and says nothing
// about it, so past a configured time it is logged once, and `clock_unmeasured_nodes` stands while any such
// node does (docs/operations.md, "Clock offset limits").

/// A heartbeat whose exchange never completes, as when a reply loses its `clock`, so the node echoes nothing.
private func unmeasuredHeartbeat(_ harness: Harness, _ node: String = Fleet.mac) async throws {
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(by: node))
  let now = Int64(harness.clock.now().timeIntervalSince1970 * 1_000)
  let moved = harness.queue.clockOffsets.exchanged(
    by: node, reporting: HeartbeatClock(state: .ok, highWater: Fleet.start, sentAtMilliseconds: now),
    receivedAt: now, repliedAt: now, at: .milliseconds(now),
    limits: harness.queue.clockOffsetLimits.limits(vaultNode: false))
  if let moved { await harness.queue.clockStandingChanged(moved) }
}

/// A heartbeat that measures nothing, then the sweep, as the coordinator's sweep service runs it.
private func unmeasuredRound(_ harness: Harness, _ node: String = Fleet.mac) async throws {
  try await unmeasuredHeartbeat(harness, node)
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

/// Nothing up to the time set; past it one line and one raise, however many heartbeats follow; both clear as
/// soon as the node is measured, with no sweep between.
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

/// A node gone silent is not alive, so it holds no alert up; back and still unmeasured it does again, without
/// a second line, being the same stretch without a measurement.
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

/// A node forgotten, as one that left the roster, or any after the coordinator restarts, starts a new
/// stretch: it is timed from when it is next heard, and logged again.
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

/// One heartbeat and then silence is not a node going on unmeasured: nothing at any check, the ones just past
/// the time set too, when the node's silence in whole seconds does not yet show it suspect.
@Test(.timeLimit(.minutes(1))) func aNodeHeardOnceAndThenSilentIsNeverLogged() async throws {
  let harness = try Harness()
  try await unmeasuredRound(harness)
  for seconds in [30, 30, 0.5, 0.4, 0.1, 1, 300] as [TimeInterval] {
    try await harness.sweep(after: seconds)
    #expect(logged(harness).isEmpty)
    #expect(raised(harness).isEmpty)
    #expect(overdue(harness) == 0)
  }
}

/// Whether the coordinator's clock takes new work, set by hand.
private final class CoordinatorClockState: Sendable {
  private let value = Mutex(ClockRefusals.neverRefused)

  var current: ClockRefusals { value.withLock { $0 } }

  func refuse() { value.withLock { $0 = ClockRefusals(refusedSeconds: 0, takingWorkSince: nil) } }

  func takeWork(since: Int64) {
    value.withLock { $0 = ClockRefusals(refusedSeconds: 0, takingWorkSince: since) }
  }
}

/// While the coordinator's own clock refuses work it flags no node, and time refused is not a node's: one
/// heard before and after is timed from when work is taken again.
@Test(.timeLimit(.minutes(1))) func timeTheCoordinatorRefusedWorkIsNotCountedAgainstANode() async throws {
  let state = CoordinatorClockState()
  let harness = try Harness(clockRefusals: { state.current })
  try await unmeasuredRound(harness)
  try await rounds(harness, seconds: 45)
  state.refuse()
  try await harness.sweep(after: 600)
  #expect(logged(harness).isEmpty)
  #expect(raised(harness).isEmpty)
  state.takeWork(since: harness.clock.unixSeconds)
  try await unmeasuredRound(harness)
  #expect(logged(harness).isEmpty)
  #expect(raised(harness).isEmpty)
  try await rounds(harness, seconds: 60)
  #expect(logged(harness).isEmpty)
  try await rounds(harness, seconds: 15)
  #expect(logged(harness).count == 1)
  #expect(firing(harness) == 1)
}

/// A sweep made while the clock refuses work checks nothing, even of a node already heard past the time set;
/// one flagged before stays flagged through it, with no clear that nothing measured.
@Test(.timeLimit(.minutes(1))) func nothingIsCheckedWhileTheCoordinatorRefusesWork() async throws {
  let state = CoordinatorClockState()
  let unchecked = try Harness(clockRefusals: { state.current })
  try await unmeasuredHeartbeat(unchecked)
  unchecked.clock.advance(by: 75)
  try await unmeasuredHeartbeat(unchecked)
  state.refuse()
  try await unchecked.queue.sweep()
  #expect(logged(unchecked).isEmpty)
  #expect(raised(unchecked).isEmpty)
  // However long it goes on being heard while work is refused.
  try await rounds(unchecked, seconds: 75)
  #expect(logged(unchecked).isEmpty)
  #expect(raised(unchecked).isEmpty)

  let flaggedState = CoordinatorClockState()
  let flagged = try Harness(clockRefusals: { flaggedState.current })
  try await unmeasuredRound(flagged)
  try await rounds(flagged, seconds: 75)
  #expect(firing(flagged) == 1)
  flaggedState.refuse()
  try await flagged.sweep(after: 600)
  flaggedState.takeWork(since: flagged.clock.unixSeconds)
  try await unmeasuredRound(flagged)
  #expect(firing(flagged) == 1)
  #expect(cleared(flagged) == 0)
  #expect(logged(flagged).count == 1)
  #expect(raised(flagged).count == 1)
}
