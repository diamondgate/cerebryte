import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer
@testable import CerebryteStorage

// A `clock-reset` replaces the mark a clock that ran ahead left in the future (docs/spec/time.md, "Reset"). The
// coordinator applies one naming itself, even while its clock refuses work, and holds any other for the node it names,
// relaying it in that node's heartbeat answers.

/// What a heartbeat answer or a refusal carries of a reset.
private struct CarriedReset: Decodable {
  let reason: String?
  let clock_reset: String?

  var reset: Data? { clock_reset.flatMap { Data(base64Encoded: $0) } }
}

private struct Publication: Decodable, Equatable {
  let node_id: String
  let replaces_high_water: Int64
  let outcome: String
}

/// A mark an hour ahead of the fleet's clock: what a node whose clock ran ahead an hour and was corrected holds.
private let futureMark = Fleet.start + 3_600

/// A heartbeat's `clock` behind `highWater`, signed now by `fleet`'s clock unless at `issuedAt`.
private func behind(_ fleet: Fleet, _ highWater: Int64 = futureMark, at issuedAt: Int64? = nil)
  -> HeartbeatClock
{
  fleet.heartbeatClock(.behind, highWater: highWater, at: issuedAt)
}

@Test(.timeLimit(.minutes(1))) func aResetOfAnotherNodeIsHeldAndRelayedWhileItsNodeReportsTheMarkItReplaces()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let reset = try fleet.clockReset(for: Fleet.mac, replaces: futureMark)
  try await coordinator.application(log: log).testInSession { client in
    let first = try await client.post("/nodes/heartbeat", try fleet.heartbeat(clock: behind(fleet)))
    #expect(first.status == .ok)
    #expect(try first.json(CarriedReset.self).reset == nil)

    let published = try await client.put("/nodes/\(Fleet.mac)/clock-reset", reset)
    #expect(published.status == .ok)
    #expect(
      try published.json(Publication.self)
        == Publication(node_id: Fleet.mac, replaces_high_water: futureMark, outcome: "held"))
    // The same bytes again change nothing.
    #expect(try await client.put("/nodes/\(Fleet.mac)/clock-reset", reset).status == .ok)

    let relayed = try await client.post("/nodes/heartbeat", try fleet.heartbeat(clock: behind(fleet)))
    #expect(try relayed.json(CarriedReset.self).reset == reset)
    // Not to a node reporting another mark, or not behind, or reporting no clock, nor to another node.
    for heartbeat in [
      try fleet.heartbeat(clock: behind(fleet, futureMark - 1)),
      try fleet.heartbeat(clock: fleet.heartbeatClock(.holding, highWater: futureMark)),
      try fleet.heartbeat(), try fleet.heartbeat(by: Fleet.otherMac, clock: behind(fleet)),
    ] {
      let answer = try await client.post("/nodes/heartbeat", heartbeat)
      #expect(answer.status == .ok)
      #expect(try answer.json(CarriedReset.self).reset == nil)
    }
    // Once it expires by the coordinator's clock it is relayed no more.
    fleet.clock.advance(by: 301)
    let late = try await client.post("/nodes/heartbeat", try fleet.heartbeat(clock: behind(fleet)))
    #expect(try late.json(CarriedReset.self).reset == nil)
  }
  #expect(coordinator.queue.metrics.value(MetricCatalog.clockResetPublishedTotal) == 1)
  let lines = log.all.filter { $0.1 == "clock_reset_published" }.map(\.2)
  #expect(lines.count == 2)
  #expect(lines.first?["outcome"] == "held")
  #expect(lines.first?["node_id"] == "\(Fleet.mac)")
  #expect(coordinator.clockGuard.status.state == .ok)
}

@Test(.timeLimit(.minutes(1))) func aResetIsRefusedUnlessSignedAsARosterForAnActiveNodeTheCoordinatorHolds()
  async throws
{
  let coordinator = try Coordinator(trust: .production)
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let body = try fleet.encode(
    ClockResetBody(nodeID: Fleet.mac, replacesHighWater: futureMark, reason: "corrected"))
  let byNode = try fleet.sign(.clockReset, body: body, by: Fleet.mac, lifetime: 300, audience: "fleet")
  let refusals: [(String, Data, HTTPResponse.Status, String)] = [
    (Fleet.mac, byNode, .forbidden, "signers_not_authorized"),
    (
      Fleet.otherMac, try fleet.clockReset(for: Fleet.mac, replaces: futureMark), .badRequest,
      "path_body_mismatch"
    ),
    ("nobody", try fleet.clockReset(for: "nobody", replaces: futureMark), .notFound, "not_found"),
    (Fleet.laptop, try fleet.clockReset(for: Fleet.laptop, replaces: futureMark), .notFound, "not_found"),
    (
      Fleet.mac, try fleet.clockReset(for: Fleet.mac, replaces: futureMark, issuedAt: Fleet.start - 500),
      .badRequest, "expired"
    ),
    (
      Fleet.mac, try fleet.clockReset(for: Fleet.mac, replaces: futureMark, issuedAt: Fleet.start + 200),
      .badRequest, "not_yet_valid"
    ),
    (
      Fleet.mac, try fleet.clockReset(body: Data(#"{"node_id":"mac-1"}"#.utf8)), .badRequest, "malformed_body"
    ),
  ]
  try await coordinator.application(log: log).test(.router) { client in
    for (node, object, status, reason) in refusals {
      let answer = try await client.put("/nodes/\(node)/clock-reset", object)
      #expect(answer.status == status, "\(reason)")
      #expect(answer.problem?.reason == reason)
    }
    // None of them is held for its node.
    let answer = try await client.post("/nodes/heartbeat", try fleet.heartbeat(clock: behind(fleet)))
    #expect(try answer.json(CarriedReset.self).reset == nil)
  }
  // Each reason is logged once within the window: the second `not_found` is only counted.
  let refused = log.all.filter { $0.1 == "clock_reset_refused" }.map(\.2)
  var reasons: [Logger.MetadataValue?] = []
  for (_, _, _, reason) in refusals where !reasons.contains(.string(reason)) {
    reasons.append(.string(reason))
  }
  #expect(refused.map { $0["reason"] } == reasons)
  #expect(refused.first?["node_id"] == "\(Fleet.mac)")
  let counted = coordinator.queue.metrics.series(MetricCatalog.clockResetRefusedTotal)
  #expect(counted[["reason": "signers_not_authorized"]] == 1)
  #expect(counted[["reason": "not_found"]] == 2)
  #expect(coordinator.queue.metrics.value(MetricCatalog.clockResetPublishedTotal) == nil)
}

/// A reset for a node the roster has suspended is not held: its node takes no work to be reset for.
@Test(.timeLimit(.minutes(1))) func aResetForASuspendedNodeIsNotHeld() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  let suspended = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].status = .suspended
    }
  }
  _ = try await coordinator.queue.publishRoster(suspended.encoded)
  try await coordinator.application(log: CapturedLog()).test(.router) { client in
    let answer = try await client.put(
      "/nodes/\(Fleet.linux)/clock-reset",
      try fleet.clockReset(for: Fleet.linux, replaces: futureMark, rosterVersion: 2))
    #expect(answer.status == .notFound)
    #expect(answer.problem?.reason == "not_found")
    let active = try await client.put(
      "/nodes/\(Fleet.mac)/clock-reset",
      try fleet.clockReset(for: Fleet.mac, replaces: futureMark, rosterVersion: 2))
    #expect(active.status == .ok)
  }
}

/// Anyone can publish a reset, so `clock_reset_refused` is logged at most once per reason within its window, 60 s
/// by default, with how many were suppressed since the last; every refusal is counted.
@Test(.timeLimit(.minutes(1))) func refusedResetsAreLoggedOncePerReasonWithinTheWindow() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let garbage = Data("not a signed object".utf8)
  try await coordinator.application(log: log).test(.router) { client in
    for _ in 0..<3 { _ = try await client.put("/nodes/\(Fleet.mac)/clock-reset", garbage) }
    coordinator.fleet.clock.advance(by: 59)
    _ = try await client.put("/nodes/\(Fleet.mac)/clock-reset", garbage)
    coordinator.fleet.clock.advance(by: 1)
    _ = try await client.put("/nodes/\(Fleet.mac)/clock-reset", garbage)
  }
  let lines = log.lines("clock_reset_refused")
  #expect(lines.map { $0["suppressed"] } == ["0", "3"])
  let reason = try #require(lines.first?["reason"]).description
  #expect(
    coordinator.queue.metrics.series(MetricCatalog.clockResetRefusedTotal)[[
      "reason": Reason(token: reason).rawValue
    ]] == 5)
}

/// Once a reset naming the coordinator is applied, a claim or heartbeat from a node signed no later than the latest
/// the coordinator took from it before is refused 409 `signed_before_reset`, and counted with the queue's refusals,
/// not as refused by the clock; one signed later is taken.
@Test(.timeLimit(.minutes(1))) func theAPIRefusesAClaimOrHeartbeatSignedNoLaterThanItsNodesFloor()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  guard
    case .pinned = try await coordinator.queue.pinCoordinatorIdentity(
      nodeID: Fleet.otherMac, publicKey: fleet.key(Fleet.otherMac).publicKey, requestID: UUID())
  else { throw CoordinatorTestError.unexpected }
  let heard = Fleet.start - 1
  _ = try await coordinator.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac, issuedAt: heard))
  #expect(try await coordinator.queue.claim(try fleet.claim(by: Fleet.mac, issuedAt: heard)) == .noWork)
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  let claim = try fleet.claim(by: Fleet.mac, issuedAt: heard)
  let heartbeat = try fleet.heartbeat(by: Fleet.mac, issuedAt: heard)
  try await coordinator.application().testInSession { client in
    let applied = try await client.put(
      "/nodes/\(Fleet.otherMac)/clock-reset", try fleet.clockReset(for: Fleet.otherMac, replaces: futureMark))
    #expect(applied.status == .ok)
    #expect(coordinator.clockGuard.status.state == .ok)
    for (uri, object) in [("/attempts/claim", claim), ("/nodes/heartbeat", heartbeat)] {
      let refused = try await client.post(uri, object)
      #expect(refused.status == .conflict)
      #expect(refused.problem?.reason == "signed_before_reset")
    }
    let taken = try await client.post(
      "/nodes/heartbeat", try fleet.heartbeat(by: Fleet.mac, issuedAt: Fleet.start))
    #expect(taken.status == .ok)
    let claimed = try await client.post(
      "/attempts/claim", try fleet.claim(by: Fleet.mac, issuedAt: Fleet.start))
    #expect(claimed.status == .noContent)
  }
  let metrics = coordinator.queue.metrics
  #expect(metrics.series(MetricCatalog.clockWorkRefusedTotal).isEmpty)
  for operation in ["claimJob", "reportHeartbeat"] {
    #expect(
      metrics.value(
        MetricCatalog.queueRejectionsTotal, ["operation": operation, "reason": "signed_before_reset"]) == 1)
  }
}

/// Once a reset naming the coordinator is applied, a reset of another node, signed before that, is refused 409
/// `reset_predates_coordinator_reset` while the node's floor is ahead of the coordinator's time, and counted and
/// logged as a refused reset; one signed since is held.
@Test(.timeLimit(.minutes(1))) func theAPIRefusesAResetSignedBeforeTheCoordinatorsWhileItsNodesFloorIsAhead()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  guard
    case .pinned = try await coordinator.queue.pinCoordinatorIdentity(
      nodeID: Fleet.otherMac, publicKey: fleet.key(Fleet.otherMac).publicKey, requestID: UUID())
  else { throw CoordinatorTestError.unexpected }
  // Signed ahead of the coordinator's clock, within the tolerance: the node's floor is ahead of the time it resets to.
  _ = try await coordinator.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac, issuedAt: Fleet.start + 100))
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  let applied = fleet.clock.unixSeconds
  try await coordinator.application(log: log).test(.router) { client in
    let own = try await client.put(
      "/nodes/\(Fleet.otherMac)/clock-reset", try fleet.clockReset(for: Fleet.otherMac, replaces: futureMark))
    #expect(own.status == .ok)
    let refused = try await client.put(
      "/nodes/\(Fleet.mac)/clock-reset",
      try fleet.clockReset(for: Fleet.mac, replaces: futureMark, issuedAt: applied - 1))
    #expect(refused.status == .conflict)
    #expect(refused.problem?.reason == "reset_predates_coordinator_reset")
    let held = try await client.put(
      "/nodes/\(Fleet.mac)/clock-reset", try fleet.clockReset(for: Fleet.mac, replaces: futureMark))
    #expect(try held.json(Publication.self).outcome == "held")
  }
  #expect(
    coordinator.queue.metrics.series(MetricCatalog.clockResetRefusedTotal) == [
      ["reason": "reset_predates_coordinator_reset"]: 1
    ])
  #expect(log.lines("clock_reset_refused").map { $0["reason"] } == ["reset_predates_coordinator_reset"])
}

/// A coordinator behind its mark refuses every reset but one naming itself, which its guard applies at once.
/// The coordinator agrees to a reset of its own mark only while it is issued no further ahead of its system clock
/// than its refuse limit, `clock_offset_refuse_milliseconds`, held to the backwards limit: one 4 s ahead is refused
/// `clock_disagrees` at a 3 s limit and applied at the 5 s default. This coordinator's clock is set back on purpose.
@Test(.timeLimit(.minutes(1)), arguments: [(3_000, false), (5_000, true)] as [(Int64, Bool)])
func aResetOfTheCoordinatorsMarkMustAgreeWithItsClockWithinItsRefuseLimit(refuse: Int64, applies: Bool)
  async throws
{
  var limits = ClockOffsetLimitSettings()
  limits.refuseMilliseconds = refuse
  let coordinator = try Coordinator(clockOffsetLimits: limits)
  let fleet = coordinator.fleet
  guard
    case .pinned = try await coordinator.queue.pinCoordinatorIdentity(
      nodeID: Fleet.otherMac, publicKey: fleet.key(Fleet.otherMac).publicKey, requestID: UUID())
  else { throw CoordinatorTestError.unexpected }
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  let ahead = try fleet.clockReset(
    for: Fleet.otherMac, replaces: futureMark, issuedAt: fleet.clock.unixSeconds + 4)
  try await coordinator.application().test(.router) { client in
    let answer = try await client.put("/nodes/\(Fleet.otherMac)/clock-reset", ahead)
    if applies {
      #expect(answer.status == .ok)
      #expect(coordinator.clockGuard.status.highWater == Fleet.start)
    } else {
      #expect(answer.problem?.reason == "clock_disagrees")
      #expect(coordinator.clockGuard.status.highWater == futureMark)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aCoordinatorBehindItsMarkAppliesAResetNamingItselfAndNoOther()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  guard
    case .pinned = try await coordinator.queue.pinCoordinatorIdentity(
      nodeID: Fleet.otherMac, publicKey: fleet.key(Fleet.otherMac).publicKey, requestID: UUID())
  else { throw CoordinatorTestError.unexpected }
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  #expect(coordinator.clockGuard.status.state == .behind)
  let log = CapturedLog()
  let own = try fleet.clockReset(for: Fleet.otherMac, replaces: futureMark)
  try await coordinator.application(log: log).test(.router) { client in
    let other = try await client.put(
      "/nodes/\(Fleet.mac)/clock-reset", try fleet.clockReset(for: Fleet.mac, replaces: futureMark))
    #expect(other.status == .serviceUnavailable)
    #expect(other.problem?.reason == "clock_behind")
    let mismatched = try await client.put(
      "/nodes/\(Fleet.otherMac)/clock-reset",
      try fleet.clockReset(for: Fleet.otherMac, replaces: futureMark - 1))
    #expect(mismatched.status == .conflict)
    #expect(mismatched.problem?.reason == "mark_mismatch")

    let applied = try await client.put("/nodes/\(Fleet.otherMac)/clock-reset", own)
    #expect(applied.status == .ok)
    #expect(
      try applied.json(Publication.self)
        == Publication(node_id: Fleet.otherMac, replaces_high_water: futureMark, outcome: "applied"))
    #expect(coordinator.clockGuard.status.highWater == Fleet.start)
    // Its quarantine was carried out at once: the coordinator takes work again, its mark the reset's own.
    #expect(coordinator.clockGuard.status.state == .ok)
    #expect(log.all.contains { $0.1 == "session_closed" } == false)
    let again = try await client.put("/nodes/\(Fleet.otherMac)/clock-reset", own)
    #expect(again.status == .conflict)
    #expect(again.problem?.reason == "mark_mismatch")
  }
  let metrics = coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.clockResetAppliedTotal) == 1)
  #expect(metrics.value(MetricCatalog.clockResetPublishedTotal) == 1)
  #expect(metrics.value(MetricCatalog.clockWorkRefusedTotal, ["operation": "publishClockReset"]) == 1)
  #expect(metrics.series(MetricCatalog.clockResetRefusedTotal)[["reason": "mark_mismatch"]] == 2)
  let alert = try #require(log.all.first { $0.1 == "clock_reset_applied" })
  #expect(alert.2["alert"] == "true")
  #expect(alert.2["replaced_high_water"] == "\(futureMark)")
  #expect(alert.2["high_water"] == "\(Fleet.start)")
  #expect(alert.2["reset_hash"] == "\(try SignedObject(parsing: own).contentHash.lowercaseHex)")
  #expect(log.all.contains { $0.1 == "clock_state_changed" && $0.2["to"] == "quarantined" })
  #expect(log.all.contains { $0.1 == "clock_state_changed" && $0.2["to"] == "ok" })
  let accepted = log.all.filter { $0.1 == "development_key_accepted" }.map { $0.2["object_type"] }
  #expect(accepted == ["clock-reset"])
}

/// A node whose clock was ahead when its last heartbeat was accepted is refused `stale_heartbeat` once corrected,
/// with the reset held for it, and accepted earlier than that heartbeat only once it reports the reset applied:
/// once.
@Test(.timeLimit(.minutes(1))) func theStaleHeartbeatMarkGivesWayOnlyOnceTheNodeReportsTheResetApplied()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let ahead = Fleet.start + 100
  let reset = try fleet.clockReset(for: Fleet.mac, replaces: ahead, issuedAt: Fleet.start + 2)
  try await coordinator.application().testInSession { client in
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat(issuedAt: ahead)).status == .ok)
    let corrected = try fleet.heartbeat(
      issuedAt: Fleet.start + 1, clock: behind(fleet, ahead, at: Fleet.start + 1))
    let refused = try await client.post("/nodes/heartbeat", corrected)
    #expect(try refused.json(CarriedReset.self).reason == "stale_heartbeat")
    #expect(try refused.json(CarriedReset.self).reset == nil)

    #expect(try await client.put("/nodes/\(Fleet.mac)/clock-reset", reset).status == .ok)
    let carried = try await client.post(
      "/nodes/heartbeat",
      try fleet.heartbeat(issuedAt: Fleet.start + 2, clock: behind(fleet, ahead, at: Fleet.start + 2)))
    #expect(try carried.json(CarriedReset.self).reason == "stale_heartbeat")
    #expect(try carried.json(CarriedReset.self).reset == reset)

    let hash = try SignedObject(parsing: reset).contentHash
    let quarantined = { (issuedAt: Int64) in
      try fleet.heartbeat(
        issuedAt: issuedAt,
        clock: fleet.heartbeatClock(.quarantined, highWater: issuedAt, appliedReset: hash, at: issuedAt))
    }
    // Naming no reset applied: refused, whatever mark it reports.
    let unnamed = try await client.post(
      "/nodes/heartbeat",
      try fleet.heartbeat(
        issuedAt: Fleet.start + 3,
        clock: fleet.heartbeatClock(.quarantined, highWater: Fleet.start + 3, at: Fleet.start + 3)))
    #expect(unnamed.problem?.reason == "stale_heartbeat")
    // The mark still the one replaced: refused.
    let unapplied = try await client.post(
      "/nodes/heartbeat",
      try fleet.heartbeat(issuedAt: Fleet.start + 3, clock: behind(fleet, ahead, at: Fleet.start + 3)))
    #expect(unapplied.problem?.reason == "stale_heartbeat")

    let applied = try await client.post("/nodes/heartbeat", try quarantined(Fleet.start + 5))
    #expect(applied.status == .ok)
    #expect(try applied.json(CarriedReset.self).reset == nil)
    // Once only: a heartbeat signed before the one accepted is stale again.
    let older = try await client.post("/nodes/heartbeat", try quarantined(Fleet.start + 4))
    #expect(older.problem?.reason == "stale_heartbeat")
    #expect(try await client.post("/nodes/heartbeat", try quarantined(Fleet.start + 6)).status == .ok)
  }
}

// MARK: Quarantine

/// A coordinator's quarantine ends every session, drops a node's prekey and the checkpoint issued while its clock ran
/// ahead, which would keep newer genuine ones out, keeps what is not dated ahead, brings back a job submitted there,
/// then takes work again.
@Test(.timeLimit(.minutes(1))) func aCoordinatorsQuarantineEndsEverySessionAndDropsWhatIsDatedAhead()
  async throws
{
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = coordinator.queue.metrics
  let clock = CoordinatorClock(
    clockGuard: coordinator.clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics,
    logger: logger)
  // As the coordinator starts: the start's event and mark written at once.
  clock.checkpoint()
  let kept = try fleet.prekey(for: Fleet.mac, key: try PrekeyPrivateKey())
  _ = try await coordinator.queue.publishPrekey(kept)
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  _ = try await coordinator.queue.publishPrekey(
    try fleet.prekey(for: Fleet.linux, key: try PrekeyPrivateKey()))
  _ = try await coordinator.queue.publishCheckpoint(try fleet.checkpoint(of: fleet.roster))
  guard case .created = try await coordinator.queue.submit(try fleet.jobSpec()) else {
    throw CoordinatorTestError.notCreated
  }
  fleet.clock.advance(by: -3_600)

  let verified = try ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: coordinator.clockGuard.clock
  ).verify(
    try fleet.clockReset(for: Fleet.otherMac, replaces: futureMark), current: fleet.roster,
    highestEpochSeen: 1)
  try clock.apply(ClockReset(verified), as: Fleet.otherMac)

  let scene = try SessionScene()
  let instruments = sessionInstruments(logger)
  let roster = scene.roster
  let sessions = SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: logger, frameFreshness: JobObjects.heartbeatFreshness)
  let handshake = try scene.initiator()
  let (_, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  _ = try sessions.receive(finish, from: .direct)

  await clock.carryOutQuarantine(queue: coordinator.queue, sessions: sessions)
  #expect(log.closeReasons == ["clock_reset"])
  let dropped = log.lines("dated_ahead_dropped")
  #expect(dropped.map { $0["object_type"] } == ["prekey", "roster-checkpoint"])
  #expect(dropped.first?["node_id"] == "\(Fleet.linux)")
  let moved = log.lines("dated_ahead_moved")
  #expect(moved.map { $0["column"] } == ["jobs.submitted_at", "jobs.not_before"])
  #expect(moved.map { $0["count"] } == ["1", "1"])
  #expect(coordinator.clockGuard.status.state == .ok)
  // The prekey not dated ahead is still held; the node whose prekey was dropped is told it holds none.
  let held = try await coordinator.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac))
  #expect(held.prekeyID == (try SignedObject(parsing: kept).header.uniqueID))
  let droppedNode = try await coordinator.queue.heartbeat(try fleet.heartbeat(by: Fleet.linux))
  #expect(droppedNode.prekeyID == nil)
  // Carried out once: a second pass does nothing.
  await clock.carryOutQuarantine(queue: coordinator.queue, sessions: sessions)
  #expect(log.lines("dated_ahead_dropped").count == 2)
  #expect(log.lines("dated_ahead_moved").count == 2)
}

/// An attempt started while the coordinator's clock ran ahead keeps the runtime it has had: the quarantine moves its
/// start back by as far as the reset lowered the mark.
@Test(.timeLimit(.minutes(1))) func aCoordinatorsQuarantineKeepsTheRuntimeOfAnAttemptStartedAhead()
  async throws
{
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  let logger = Logger(label: "test") { _ in CapturedLog() }
  let metrics = coordinator.queue.metrics
  let clock = CoordinatorClock(
    clockGuard: coordinator.clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics,
    logger: logger)
  clock.checkpoint()
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  guard case .created = try await coordinator.queue.submit(try fleet.jobSpec()) else {
    throw CoordinatorTestError.notCreated
  }
  _ = try await coordinator.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac))
  await coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer(let offer) = try await coordinator.queue.claim(try fleet.claim(by: Fleet.mac)) else {
    throw CoordinatorTestError.unexpected
  }
  _ = try await coordinator.queue.start(
    try fleet.start(offer.jobID, attempt: offer.attempt, by: Fleet.mac), jobID: offer.jobID,
    attempt: offer.attempt)
  fleet.clock.advance(by: 600)
  let mark = coordinator.clockGuard.status.highWater
  fleet.clock.advance(by: -3_600)
  let verified = try ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: coordinator.clockGuard.clock
  ).verify(
    try fleet.clockReset(for: Fleet.otherMac, replaces: mark), current: fleet.roster, highestEpochSeen: 1)
  try clock.apply(ClockReset(verified), as: Fleet.otherMac)
  await clock.carryOutQuarantine(queue: coordinator.queue, sessions: nil)
  #expect(coordinator.clockGuard.status.state == .ok)
  let attempt = try await coordinator.queue.job(offer.jobID, for: Fleet.laptop).attempts.first
  #expect(attempt?.startedAt == Fleet.start)
}

/// A quarantine an earlier run left pending, its reset applied before the coordinator stopped, is carried out by the
/// sweep service before its first sweep.
@Test(.timeLimit(.minutes(1))) func aQuarantineLeftPendingIsCarriedOutBeforeTheFirstSweep() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  let clock = testClock(coordinator.clockGuard)
  clock.checkpoint()
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  let verified = try ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: coordinator.clockGuard.clock
  ).verify(
    try fleet.clockReset(for: Fleet.otherMac, replaces: futureMark), current: fleet.roster,
    highestEpochSeen: 1)
  try coordinator.clockGuard.applyReset(
    ClockReset(verified), nodeID: Fleet.otherMac, agreementLimit: .seconds(5))
  #expect(coordinator.clockGuard.status.state == .quarantined)

  let sleeper = ManualSleepClock()
  let service = Task {
    await SweepService(
      queue: coordinator.queue, sessions: nil, clock: clock, sleeper: sleeper, logger: Logger(label: "test")
    ).run()
  }
  defer { service.cancel() }
  try await eventually { sleeper.sleeperCount == 1 }
  #expect(coordinator.clockGuard.status.state == .ok)
}
