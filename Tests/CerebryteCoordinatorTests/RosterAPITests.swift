import CerebryteCoordinator
import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

/// The subset of the RosterState schema the tests read.
private struct RosterStateBody: Decodable, Equatable {
  let version: Int64
  let content_hash: String
  let epoch: Int64
  let development: Bool
  let checkpoint_issued_at: Int64?
}

@Test(.timeLimit(.minutes(1))) func rostersAndCheckpointsArePublishedOverTheAPI() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  let next = try fleet.successor(of: fleet.roster) { $0.minimumEngineVersion = "0.0.2" }
  try await coordinator.application().test(.router) { client in
    let first = try await client.put("/roster", fleet.roster.encoded)
    #expect(first.status == .ok)
    #expect(
      try first.json(RosterStateBody.self)
        == RosterStateBody(
          version: 1, content_hash: fleet.roster.contentHash.map { String(format: "%02x", $0) }.joined(),
          epoch: 1,
          development: true, checkpoint_issued_at: nil))
    #expect(try await client.put("/roster", fleet.roster.encoded).status == .ok)
    #expect(try await client.put("/roster", next.encoded).status == .ok)
    let checkpoint = try await client.put("/roster/checkpoint", try fleet.checkpoint(of: next))
    #expect(checkpoint.status == .ok)
    #expect(try checkpoint.json(RosterStateBody.self).checkpoint_issued_at == Fleet.start)
  }
}

@Test(.timeLimit(.minutes(1))) func refusedRostersAnswerTheirStatus() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  let rosters = try [fleet.roster].reduce(into: [VerifiedRoster]()) { chain, first in
    chain.append(first)
    for version in 2...3 {
      chain.append(
        try fleet.successor(of: chain[chain.count - 1]) { $0.minimumEngineVersion = "0.0.\(version)" })
    }
  }
  try await coordinator.application().test(.router) { client in
    // A checkpoint before any roster: none is held.
    let early = try await client.put("/roster/checkpoint", try fleet.checkpoint(of: rosters[0]))
    #expect(early.status == .serviceUnavailable)
    #expect(early.problem?.reason == "roster_unavailable")
    #expect(try await client.put("/roster", rosters[0].encoded).status == .ok)
    let cases: [(String, Data, HTTPResponse.Status, String)] = [
      ("/roster", rosters[2].encoded, .conflict, "not_based_on_current_roster"),
      ("/roster", try mirrored(rosters[0].encoded), .conflict, "replayed"),
      ("/roster", Data("junk".utf8), .badRequest, "malformed"),
      ("/roster", try Fleet(keys: .fresh).roster.encoded, .unauthorized, "invalid_signature"),
      ("/roster/checkpoint", try fleet.checkpoint(of: rosters[1]), .serviceUnavailable, "roster_stale"),
      (
        "/roster",
        try fleet.sign(
          .roster, body: fleet.encode(rosters[1].document), by: Fleet.mac, lifetime: 3600,
          audience: RosterVerifier.audience),
        .forbidden, "signers_not_authorized"
      ),
    ]
    for (path, body, status, reason) in cases {
      let response = try await client.put(path, body)
      #expect(response.status == status, "\(reason)")
      #expect(response.problem?.reason == reason)
    }
    // Signed by no key the coordinator knows: the detail tells nothing of the roster it holds.
    let unknown = try await client.put(
      "/roster",
      try fleet.sign(
        .roster, body: fleet.encode(rosters[2].document), by: "stranger", lifetime: 3600,
        audience: RosterVerifier.audience, rosterVersion: 5, signingKey: SoftwareCompositeSigningKey()))
    #expect(unknown.status == .conflict)
    #expect(unknown.problem?.reason == "not_based_on_current_roster")
    #expect(unknown.problem?.detail?.contains("version") == false)
    // Out of order either way: the detail tells a publisher which.
    let ahead = try await client.put("/roster", rosters[2].encoded)
    #expect(
      ahead.problem?.detail?.hasPrefix("ahead: based on roster version 2; the coordinator holds version 1")
        == true)
    #expect(try await client.put("/roster", rosters[1].encoded).status == .ok)
    let behind = try await client.put(
      "/roster", try fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }.encoded)
    #expect(behind.problem?.reason == "not_based_on_current_roster")
    #expect(
      behind.problem?.detail?.hasPrefix("behind: based on roster version 1; the coordinator holds version 2")
        == true)
    let outdated = try await client.put("/roster/checkpoint", try fleet.checkpoint(of: rosters[0]))
    #expect(outdated.status == .conflict)
    #expect(outdated.problem?.reason == "roster_not_current")
  }
}

@Test(.timeLimit(.minutes(1))) func aRosterForANewerEngineIsRefusedNamingBothVersions() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  var next = fleet.roster.document
  next.version = 2
  next.previousHash = fleet.roster.contentHash
  next.minimumEngineVersion = "999.0.0"
  let newer = try fleet.signByDevelopmentKey(
    .roster, body: fleet.encode(next), audience: RosterVerifier.audience)
  try await coordinator.application().test(.router) { client in
    #expect(try await client.put("/roster", fleet.roster.encoded).status == .ok)
    let response = try await client.put("/roster", newer)
    #expect(response.status == .badRequest)
    #expect(response.problem?.reason == "engine_too_old")
    #expect(
      response.problem?.detail
        == "the roster needs engine 999.0.0 or later; this engine is \(CerebryteVersion.current)")
  }
}

@Test(.timeLimit(.minutes(1))) func publishedObjectsHaveSizeLimits() async throws {
  let coordinator = try Coordinator(published: false)
  try await coordinator.application().test(.router) { client in
    let roster = try await client.put("/roster", Data(count: (1 << 20) + 1))
    #expect(roster.status == .contentTooLarge)
    #expect(roster.problem?.reason == "body_too_large")
    let checkpoint = try await client.put("/roster/checkpoint", Data(count: (64 << 10) + 1))
    #expect(checkpoint.status == .contentTooLarge)
    // At the limit the body is read and checked.
    #expect(try await client.put("/roster", Data(count: 1 << 20)).problem?.reason == "malformed")
  }
}

/// The subset of the HeartbeatResponse and Problem schemas the roster tests read.
private struct RosterCarrier: Decodable {
  let reason: String?
  let rosters: [Data]?
  let roster_version: Int64?
  let roster_checkpoint: Data?
}

/// A heartbeat's reply carries the rosters; a suspended node's refusal carries its reason alone.
@Test(.timeLimit(.minutes(1))) func heartbeatsCarryRostersAndASuspendedNodeIsToldOnlyTheReason() async throws
{
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  let suspending = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].status = .suspended
    }
  }
  try await coordinator.application().testInSession { client in
    #expect(try await client.put("/roster", fleet.roster.encoded).status == .ok)
    let checkpoint = try fleet.checkpoint(of: fleet.roster)
    #expect(try await client.put("/roster/checkpoint", checkpoint).status == .ok)
    let reply = try await client.post("/nodes/heartbeat", try fleet.heartbeat(rosterVersion: 0))
    #expect(reply.status == .ok)
    let body = try reply.json(RosterCarrier.self)
    #expect(body.rosters == [fleet.roster.encoded])
    #expect(body.roster_version == 1)
    #expect(body.roster_checkpoint == checkpoint)

    // Signatures that do not verify are answered with the reason alone.
    let forged = try await client.post(
      "/nodes/heartbeat", try fleet.heartbeat(signingKey: SoftwareCompositeSigningKey()))
    #expect(forged.status == .unauthorized)
    let forgedBody = try forged.json(RosterCarrier.self)
    #expect(forgedBody.reason == "invalid_signature")
    #expect(
      forgedBody.rosters == nil && forgedBody.roster_version == nil && forgedBody.roster_checkpoint == nil)

    #expect(try await client.put("/roster", suspending.encoded).status == .ok)
    let refused = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(refused.status == .forbidden)
    let refusal = try refused.json(RosterCarrier.self)
    #expect(refusal.reason == "signer_not_active")
    #expect(refusal.rosters == nil && refusal.roster_version == nil && refusal.roster_checkpoint == nil)
  }
}

/// A heartbeat behind an epoch rise is refused `stale_epoch` with the rosters only within its validity; outside it,
/// it is refused for its time, so a node whose clock is out of step learns that.
@Test(.timeLimit(.minutes(1))) func aStaleEpochHeartbeatOutsideItsValidityIsRefusedForItsTime() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  let now = fleet.clock.unixSeconds
  let behind = { @Sendable (issuedAt: Int64) in
    let body = try fleet.encode(
      CerebryteJobs.HeartbeatBody(
        capacity: Fleet.defaultCapacity, running: [],
        clock: fleet.heartbeatClock(.ok, highWater: issuedAt, at: issuedAt)))
    return try fleet.sign(
      .heartbeat, body: body, by: Fleet.mac, issuedAt: issuedAt, epoch: 0, rosterVersion: 0)
  }
  try await coordinator.application().testInSession { client in
    #expect(try await client.put("/roster", fleet.roster.encoded).status == .ok)
    let inTime = try await client.post("/nodes/heartbeat", try behind(now))
    #expect(inTime.status == .forbidden)
    let inTimeBody = try inTime.json(RosterCarrier.self)
    #expect(inTimeBody.reason == "stale_epoch")
    #expect(inTimeBody.rosters == [fleet.roster.encoded])
    for (issuedAt, reason) in [(now + 3_600, "not_yet_valid"), (now - 3_600, "expired")] {
      let refused = try await client.post("/nodes/heartbeat", try behind(issuedAt))
      #expect(refused.status == .badRequest)
      let refusal = try refused.json(RosterCarrier.self)
      #expect(refusal.reason == reason)
      #expect(refusal.rosters == nil && refusal.roster_version == nil && refusal.roster_checkpoint == nil)
    }
  }
}

/// Every refused publication and directory read is counted, and logged at most once a minute per reason, with the
/// refusals not logged since: anyone can send one, as often as they like. Only the queue decides which are raised.
@Test(.timeLimit(.minutes(1))) func refusedPublicationsAndReadsAreLoggedOnceAMinutePerReason() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let junk = Data("junk".utf8)
  try await coordinator.application(log: log).test(.router) { client async throws in
    for _ in 0..<100 { #expect(try await client.put("/roster", junk).status == .badRequest) }
    for _ in 0..<3 { #expect(try await client.put("/roster/checkpoint", junk).status == .badRequest) }
    for _ in 0..<5 { #expect(try await client.post("/directory", junk).status == .badRequest) }
    let read = try coordinator.fleet.directoryRequest()
    #expect(try await client.post("/directory", read).status == .ok)
    #expect(try await client.post("/directory", read).status == .conflict)
    coordinator.fleet.clock.advance(by: 60)
    #expect(try await client.put("/roster", junk).status == .badRequest)
    #expect(try await client.put("/roster/checkpoint", junk).status == .badRequest)
    #expect(try await client.post("/directory", junk).status == .badRequest)
  }
  func lines(_ token: String) -> [[String?]] {
    log.all.filter { $0.1 == token }.map { entry in
      ["\(entry.0)", entry.2["reason"]?.description, entry.2["suppressed"]?.description]
    }
  }
  #expect(
    lines("roster_publication_refused") == [["info", "malformed", "0"], ["info", "malformed", "99"]])
  #expect(
    lines("roster_checkpoint_publication_refused") == [
      ["info", "malformed", "0"], ["info", "malformed", "2"],
    ])
  #expect(
    lines("directory_request_refused") == [
      ["info", "malformed", "0"], ["info", "replayed", "0"], ["info", "malformed", "4"],
    ])
  #expect(
    coordinator.queue.metrics.series(MetricCatalog.rosterRejectionsTotal) == [
      ["source": "publish", "reason": "malformed"]: 101
    ])
  #expect(
    coordinator.queue.metrics.series(MetricCatalog.rosterCheckpointRejectionsTotal) == [
      ["source": "publish", "reason": "malformed"]: 4
    ])
  #expect(
    coordinator.queue.metrics.value(MetricCatalog.directoryRequestsTotal, ["result": "refused"]) == 7)
}
