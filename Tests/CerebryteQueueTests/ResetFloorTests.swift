import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A reset of the coordinator's mark keeps, for each node, the latest `issued_at` of a claim or heartbeat it took from
// that node before the reset, and refuses a claim or heartbeat signed no later than that: one may be a copy whose
// replay record the clock that ran ahead pruned (docs/spec/time.md, "Claims and heartbeats signed before a reset").

/// How far the coordinator and the Mac ran ahead together, from one wrong time source.
private let ahead: Int64 = 3_600

/// The Mac heartbeats and claims while it and the coordinator run ahead together; the sweep there, 600 s on, prunes
/// every replay record, as the next insert would. Then the coordinator's clock is corrected, a second after it first
/// ran ahead, and its reset applied. Returns the heartbeat and claim signed ahead.
private func ranAheadTogether(_ harness: Harness) async throws -> (heartbeat: Data, claim: Data) {
  harness.clock.advance(by: TimeInterval(ahead))
  let heartbeat = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(heartbeat)
  let claim = try harness.fleet.claim(by: Fleet.mac)
  #expect(try await harness.queue.claim(claim) == .noWork)
  harness.clock.advance(by: 600)
  try await harness.queue.sweep()
  try harness.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  harness.clock.advance(by: TimeInterval(-ahead - 600 + 1))
  try await harness.applyReset(lowered: ahead + 599)
  return (heartbeat, claim)
}

/// The Mac's heartbeat now, reporting that it applied `reset`.
private func heartbeat(_ harness: Harness, naming reset: Data?, issuedAt: Int64? = nil) throws -> Data {
  let now = harness.clock.unixSeconds
  return try harness.fleet.heartbeat(
    issuedAt: issuedAt ?? now,
    clock: harness.fleet.heartbeatClock(.ok, highWater: now, appliedReset: reset, at: issuedAt ?? now))
}

/// A reset of the Mac's own mark, held for its heartbeats, signed at `issuedAt`: its content hash.
private func heldReset(
  _ harness: Harness, for node: String = Fleet.mac, replaces: Int64 = Fleet.start + ahead,
  issuedAt: Int64? = nil
) async throws -> Data {
  try await harness.queue.holdClockReset(
    try harness.fleet.clockReset(for: node, replaces: replaces, issuedAt: issuedAt), for: node
  ).contentHash
}

/// `encoded`, a reset of the Mac's mark, held as publishing it would hold it but for the checks of the publication:
/// as one held before the coordinator's reset was applied. Its content hash.
private func heldUnguarded(_ harness: Harness, _ encoded: Data) throws -> Data {
  let reset = HeldClockReset(try harness.queue.verifyClockReset(encoded, for: Fleet.mac))
  try harness.database.withConnection { try $0.holdClockReset(reset, at: harness.clock.unixSeconds) }
  return reset.contentHash
}

/// The node's claims and heartbeats signed while it ran ahead with the coordinator are after the reset's time, so
/// the reset's time alone does not refuse their copies once true time comes within the tolerance of them, fresh
/// again: the node's floor does.
@Test(.timeLimit(.minutes(1))) func copiesSignedByANodeThatRanAheadWithTheCoordinatorAreRefused() async throws
{
  let harness = try Harness(trust: .production)
  let copies = try await ranAheadTogether(harness)
  harness.clock.advance(by: TimeInterval(Fleet.start + ahead - 100 - harness.clock.unixSeconds))
  _ = try await harness.submit()
  await expectRejection(.signedBeforeReset) { try await harness.queue.heartbeat(copies.heartbeat) }
  await expectRejection(.signedBeforeReset) { try await harness.queue.claim(copies.claim) }
}

/// A node that ran ahead with the coordinator, its own clock corrected and reset since, is taken again by its
/// heartbeats once they name that reset, signed after the coordinator's. It claims nothing until its clock passes its
/// floor: a claim names no reset, so nothing tells a new one from a copy.
@Test(.timeLimit(.minutes(1))) func aNodeThatRanAheadHeartbeatsOnceResetButClaimsOnlyPastItsFloor()
  async throws
{
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  harness.clock.advance(by: 10)
  let reset = try await heldReset(harness)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: reset))
  await expectRejection(.signedBeforeReset) { try await harness.queue.claim(try harness.fleet.claim()) }
  harness.clock.advance(by: 15)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: reset))
  await expectRejection(.signedBeforeReset) { try await harness.queue.claim(try harness.fleet.claim()) }
  harness.clock.advance(by: TimeInterval(Fleet.start + ahead + 1 - harness.clock.unixSeconds))
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: reset))
  #expect(try await harness.queue.claim(try harness.fleet.claim()) == .noWork)
}

/// What a heartbeat signed no later than its node's floor reports, and when it was signed.
enum BelowTheFloor: CaseIterable, Sendable {
  /// Names no reset, as one signed while the node ran ahead does.
  case namesNoReset
  /// Names a reset of its node signed before the coordinator's, which one signed while the node ran ahead may name.
  case namesAResetSignedBeforeTheCoordinators
  /// Names a reset of its node signed since the coordinator's, but is signed before the coordinator's itself.
  case namesItsResetButSignedBeforeTheCoordinators
  case namesAResetNotHeld
  case namesAnotherNodesReset
}

/// A heartbeat below its node's floor is let through only when it names a reset of its node signed since the
/// coordinator's, and is signed since itself: a copy, signed before the coordinator's reset, can name no such reset.
/// But for the one signed before, each is signed after the node's last accepted heartbeat, which names its reset, so
/// only the floor refuses it.
@Test(.timeLimit(.minutes(1)), arguments: BelowTheFloor.allCases)
func aHeartbeatBelowItsFloorIsLetThroughOnlyForItsResetSinceTheCoordinators(_ case: BelowTheFloor)
  async throws
{
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  let applied = harness.clock.unixSeconds
  harness.clock.advance(by: 10)
  let earlier = try heldUnguarded(
    harness,
    try harness.fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + ahead - 1, issuedAt: applied - 1))
  let since = try await heldReset(harness)
  let others = try await heldReset(harness, for: Fleet.otherMac)
  if `case` != .namesItsResetButSignedBeforeTheCoordinators {
    _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: since))
    harness.clock.advance(by: 5)
  }
  let refused =
    switch `case` {
    case .namesNoReset: try heartbeat(harness, naming: nil)
    case .namesAResetSignedBeforeTheCoordinators: try heartbeat(harness, naming: earlier)
    case .namesItsResetButSignedBeforeTheCoordinators:
      try heartbeat(harness, naming: since, issuedAt: applied - 1)
    case .namesAResetNotHeld: try heartbeat(harness, naming: Data(repeating: 7, count: 32))
    case .namesAnotherNodesReset: try heartbeat(harness, naming: others)
    }
  await expectRejection(.signedBeforeReset) { try await harness.queue.heartbeat(refused) }
  harness.clock.advance(by: 5)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: since))
}

/// A node that ran ahead with the coordinator, its own clock corrected since, is behind its own mark. Below its
/// floor, its heartbeats are refused as older than its last, not for the floor, so each refusal carries the reset
/// held for it, as a heartbeat answer would: the node applies it, and is taken again.
@Test(.timeLimit(.minutes(1))) func aNodeThatRanAheadIsRelayedItsResetBelowItsFloor() async throws {
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  harness.clock.advance(by: 10)
  let reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + ahead)
  _ = try await harness.queue.holdClockReset(reset, for: Fleet.mac)
  let behind = try harness.fleet.heartbeat(
    clock: harness.fleet.heartbeatClock(.behind, highWater: Fleet.start + ahead))
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(behind) }
  #expect(await harness.queue.clockReset(forRefused: behind, .staleHeartbeat) == reset)
}

/// A node behind its own mark below its floor shows a set-back in its signed `clock`, but nothing tells its heartbeat
/// from a copy whose replay record the clock that ran ahead pruned: it counts nothing toward the node's liveness.
@Test(.timeLimit(.minutes(1))) func aSetBackBelowItsNodesFloorCreditsNothing() async throws {
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  harness.clock.advance(by: 10)
  let behind = try harness.fleet.heartbeat(
    clock: harness.fleet.heartbeatClock(.behind, highWater: Fleet.start + ahead))
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(behind) }
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeHeartbeatsCreditedTotal, ["node": Fleet.mac]) == nil)
  #expect(!harness.notices.all.contains { if case .heartbeatCredited = $0 { true } else { false } })
}

/// A reset of a node signed before the coordinator's latest was applied is refused while that node's floor is ahead of
/// the coordinator's time: the node's heartbeats naming it would stay below the floor, and once the node applied it,
/// it is no longer behind and takes no other. Nothing is held. One signed at that time is held.
@Test(.timeLimit(.minutes(1))) func aResetSignedBeforeTheCoordinatorsIsRefusedWhileItsNodesFloorIsAhead()
  async throws
{
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  let applied = harness.clock.unixSeconds
  harness.clock.advance(by: 10)
  await expectRejection(.resetPredatesCoordinatorReset) {
    try await heldReset(harness, issuedAt: applied - 1)
  }
  #expect(try harness.database.withConnection { try $0.clockResets(of: Fleet.mac) }.isEmpty)
  let held = try await heldReset(harness, issuedAt: applied)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: held))
}

/// A reset signed before the coordinator's latest was applied is held as any other for a node whose floor is not
/// ahead of the coordinator's time, whose heartbeats are signed above it, and for a node it never heard from before
/// that reset, which has no floor.
@Test(.timeLimit(.minutes(1))) func aResetSignedBeforeTheCoordinatorsIsHeldForANodeWhoseFloorIsNotAhead()
  async throws
{
  let harness = try Harness(trust: .production)
  harness.clock.advance(by: 200)
  _ = try await harness.heartbeat(Fleet.mac)
  let floor = harness.clock.unixSeconds
  harness.clock.advance(by: -199)
  let applied = harness.clock.unixSeconds
  try await harness.applyReset(lowered: 199)
  harness.clock.advance(by: TimeInterval(floor - 1 - applied))
  await expectRejection(.resetPredatesCoordinatorReset) {
    try await heldReset(harness, issuedAt: applied - 1)
  }
  _ = try await heldReset(harness, for: Fleet.otherMac, issuedAt: applied - 1)
  harness.clock.advance(by: 1)
  _ = try await heldReset(harness, issuedAt: applied - 1)
  #expect(try harness.database.withConnection { try $0.clockResets(of: Fleet.mac) }.count == 1)
}

/// A heartbeat is let through below its floor for a reset of its node signed since the latest of the coordinator's,
/// not since an earlier one.
@Test(.timeLimit(.minutes(1))) func theHeartbeatExceptionCountsFromTheCoordinatorsLatestReset() async throws {
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  harness.clock.advance(by: 10)
  let first = try await heldReset(harness)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: first))
  harness.clock.advance(by: 10)
  try await harness.applyReset(lowered: 1)
  harness.clock.advance(by: 5)
  await expectRejection(.signedBeforeReset) {
    try await harness.queue.heartbeat(try heartbeat(harness, naming: first))
  }
  let second = try await heldReset(harness, replaces: harness.clock.unixSeconds)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: second))
}

/// A claim counts toward its node's floor: one signed after the node's last heartbeat raises it above that
/// heartbeat's time.
@Test(.timeLimit(.minutes(1))) func aClaimSignedAfterItsNodesLastHeartbeatRaisesItsFloor() async throws {
  let harness = try Harness(trust: .production)
  let heard = harness.clock.unixSeconds
  _ = try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: 10)
  #expect(try await harness.queue.claim(try harness.fleet.claim()) == .noWork)
  try harness.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  harness.clock.advance(by: 1)
  try await harness.applyReset(lowered: 1)
  await expectRejection(.signedBeforeReset) {
    try await harness.queue.claim(try harness.fleet.claim(issuedAt: heard + 5))
  }
  await expectRejection(.signedBeforeReset) {
    try await harness.queue.heartbeat(try harness.fleet.heartbeat(issuedAt: heard + 10))
  }
  #expect(try await harness.queue.claim(try harness.fleet.claim()) == .noWork)
}

/// A second reset takes its floors from all the coordinator took before it, what the node signed since the first
/// reset too.
@Test(.timeLimit(.minutes(1))) func aSecondResetTakesItsFloorsFromWhatTheNodeSignedSinceTheFirst()
  async throws
{
  let harness = try Harness(trust: .production)
  let heard = harness.clock.unixSeconds
  _ = try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: 1)
  try await harness.applyReset(lowered: 1)
  harness.clock.advance(by: 30)
  _ = try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: 1)
  try await harness.applyReset(lowered: 1)
  await expectRejection(.signedBeforeReset) {
    try await harness.queue.claim(try harness.fleet.claim(issuedAt: heard + 20))
  }
  #expect(try await harness.queue.claim(try harness.fleet.claim()) == .noWork)
}

/// The floors are stored: a queue started again on the same database refuses as the first did.
@Test(.timeLimit(.minutes(1))) func aRestartedQueueKeepsEachNodesFloor() async throws {
  let harness = try Harness(trust: .production)
  _ = try await ranAheadTogether(harness)
  let latest = harness.latestReset.current
  let restarted = JobQueue(
    database: harness.database, roster: harness.roster, clock: harness.fleet.clock, sleeper: harness.sleeper,
    metrics: .forTests(), latestClockReset: { latest })
  await expectRejection(.signedBeforeReset) { try await restarted.claim(try harness.fleet.claim()) }
}

/// A heartbeat let through below its node's floor, for the node's own reset, releases no held offer: it is signed
/// before the claim the node made while it ran ahead, which drew the offer, so it says nothing of it. The offer stays
/// held until the node's clock passes that claim.
@Test(.timeLimit(.minutes(1))) func aHeartbeatBelowItsFloorReleasesNoHeldOffer() async throws {
  let harness = try Harness(trust: .production)
  var sideEffects = Fleet.defaultSchedule
  sideEffects.retrySafety = .sideEffects
  harness.clock.advance(by: TimeInterval(ahead))
  _ = try await harness.submit(schedule: sideEffects, lifetime: 2 * ahead)
  let offer = try await harness.offer()
  harness.clock.advance(by: TimeInterval(-ahead + 1))
  try await harness.applyReset(lowered: ahead - 1)
  harness.clock.advance(by: 10)
  let reset = try await heldReset(harness)
  _ = try await harness.queue.heartbeat(try heartbeat(harness, naming: reset))
  harness.clock.advance(by: 55)
  #expect(try await harness.queue.heartbeat(try heartbeat(harness, naming: reset)).attempts.isEmpty)
  #expect(try await harness.job(offer.jobID).attempts.map(\.state) == [.offered])
  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.claim(Fleet.otherMac) == nil)
}
