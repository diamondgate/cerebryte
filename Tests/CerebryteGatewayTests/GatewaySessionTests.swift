import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

// The gateway's routed sessions and the operations of its API, through a device's own session client.

/// A labeled decision of the gateway's on `model.invoke`.
private func decision(_ result: String, _ reason: String) -> [String: String] {
  ["verifier": "gateway", "permission": "model.invoke", "result": result, "reason": reason]
}

/// Each device is listed the routes its grant covers, in the routes file's order: an exact entry and a prefix, every
/// route for a binding with no scope, and none for one that covers none, which is still a 200. Each route's decision
/// is counted as the gateway's.
@Test(.timeLimit(.minutes(1))) func aDeviceIsListedTheRoutesItsGrantCovers() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let carrier = InProcessGatewayCarrier(gateway.sessions)
  let phone = try scene.device(Fleet.phone, carrier: carrier)
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  let laptop = try scene.device(Fleet.laptop, carrier: carrier)
  #expect(try await laptop.listing() == .success(["claude-opus", "local-small", "claude-haiku"]))
  let tablet = try scene.device(GatewayScene.tablet, key: scene.tabletKey, carrier: carrier)
  #expect(try await tablet.listing() == .success([]))
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      decision("allowed", "none"): 5, decision("denied", "out_of_scope"): 4,
    ])
  #expect(
    scene.log.entries("session_read").map { $0.metadata["status"]?.description } == ["200", "200", "200"])
}

/// A peer that holds no `model.invoke` binding at all, an agent or a node, is refused 403 `permission_not_granted`,
/// decided once, whatever the routes.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.agent, Fleet.mac])
func aPeerWithoutTheGrantIsRefusedTheListing(peer: String) async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let device = try scene.device(peer, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await device.listing() == .failure(ListingRefusal(403, "permission_not_granted")))
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      decision("denied", "permission_not_granted"): 1
    ])
}

/// A binding that has expired is refused for that reason, as the evaluator gives it.
@Test(.timeLimit(.minutes(1))) func aPeerWhoseBindingExpiredIsRefusedForThat() async throws {
  let scene = try GatewayScene()
  let expired = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.phone {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings.append(
        GatewayScene.binding("model-user", expires: Fleet.start - 1))
    }
  }
  let chain = [scene.fleet.roster, scene.roster, expired]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .failure(ListingRefusal(403, "binding_expired")))
}

/// A listing keeps the routes file's order around the routes it leaves out: `claude-*` lists the first route and the
/// last, not the one between.
@Test(.timeLimit(.minutes(1))) func aListingKeepsTheFilesOrderAroundTheRoutesLeftOut() async throws {
  let scene = try GatewayScene()
  let claude = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.phone {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings.append(GatewayScene.binding("model-user", routes: ["claude-*"]))
    }
  }
  let chain = [scene.fleet.roster, scene.roster, claude]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .success(["claude-opus", "claude-haiku"]))
}

/// A device whose only `model.invoke` grant carries `condition: device` is refused 403 `presence_required`: a session
/// carries no presence, so it holds no live grant whose condition a session meets. Decided once.
@Test(.timeLimit(.minutes(1))) func aGrantThatNeedsPresenceIsRefusedForIt() async throws {
  let scene = try GatewayScene()
  let present = try scene.fleet.successor(of: scene.roster) { document in
    document.roles.append(
      RosterRole(
        name: "model-user-present", builtin: false,
        grants: [Grant(permission: "model.invoke", scope: GrantScope(), condition: .device)]))
    for index in document.identities.indices where document.identities[index].id == Fleet.phone {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings.append(GatewayScene.binding("model-user-present"))
    }
  }
  let chain = [scene.fleet.roster, scene.roster, present]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .failure(ListingRefusal(403, "presence_required")))
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [decision("denied", "presence_required"): 1])
}

/// A frame over the largest a frame may be is refused 413 `body_too_large`, as the coordinator refuses it, before
/// anything of it is read; one of the largest size is read, and refused for what it holds.
@Test(.timeLimit(.minutes(1))) func aFrameOverTheLargestIsRefusedForItsSize() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  await #expect(throws: GatewayProblem.bodyTooLarge) {
    _ = try await gateway.sessions.exchange(Data(count: Frame.maximumCount + 1), from: .direct)
  }
  await #expect {
    _ = try await gateway.sessions.exchange(Data(count: Frame.maximumCount), from: .direct)
  } throws: { error in
    (error as? GatewayProblem).map { $0 != .bodyTooLarge } ?? false
  }
  #expect(GatewayProblem.bodyTooLarge.status == 413)
  #expect(GatewayProblem.bodyTooLarge.reason == "body_too_large")
}

/// A hello is for the gateway only when its audience is the gateway's roster id and its service the model service:
/// one for the coordinator's audience, or for the model service of another node, is refused `wrong_audience` before
/// anything of it is held.
@Test(.timeLimit(.minutes(1))) func aHelloForAnotherAudienceIsRefused() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  func hello(_ service: ResponderService, to responder: String) throws -> Data {
    try SessionInitiator(
      identity: SessionIdentity(id: Fleet.phone, key: scene.fleet.key(Fleet.phone)), responder: responder,
      service: service, roster: scene.roster, highestEpochSeen: scene.roster.document.epoch,
      clock: scene.clock
    ).hello
  }
  for hello in [try hello(.coordinator, to: GatewayScene.gateway), try hello(.model, to: Fleet.mac)] {
    #expect(throws: GatewayProblem.session(.handshake(.object(.wrongAudience)))) {
      try gateway.sessions.open(hello, from: .direct)
    }
  }
  #expect(GatewayProblem.session(.handshake(.object(.wrongAudience))).status == 403)
}

/// A request for no operation of the gateway's API is 404 `not_found`, inside its session, which goes on.
@Test(.timeLimit(.minutes(1))) func aRequestForNoOperationIsNotFound() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  for request in [
    SessionRequest(method: "GET", path: "/jobs"), SessionRequest(method: "POST", path: "/model/routes"),
    SessionRequest(method: "GET", path: "/model/routes/extra"),
  ] {
    let response = try await phone.client.send(request)
    #expect(response.status == 404)
    #expect(try JSONDecoder().decode([String: String].self, from: response.body) == ["reason": "not_found"])
  }
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
}

/// A hello through a relay from a peer whose roster entry has no `client` mark is refused `relay_not_allowed`.
@Test(.timeLimit(.minutes(1))) func aRelayedHelloFromAPeerWithoutTheClientMarkIsRefused() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions, from: .relay))
  await #expect {
    _ = try await phone.listing()
  } throws: { error in
    refusedReason(error) == "relay_not_allowed"
  }
}

/// A peer holds no more sessions with the gateway than `sessions_per_identity`, and sends no more requests than its
/// budget: one over it is answered 429 `rate_limited` in its session.
@Test(.timeLimit(.minutes(1))) func theSessionAndRequestLimitsHold() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.rateLimits.requestsPerMinute = 10
  settings.sessions.perIdentity = 2
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings)
  let carrier = InProcessGatewayCarrier(gateway.sessions)
  let phones = try (0..<3).map { _ in try scene.device(Fleet.phone, carrier: carrier) }
  for phone in phones { #expect(try await phone.listing() == .success(["claude-opus", "local-small"])) }
  #expect(scene.log.entries("session_closed").map { $0.metadata["reason"]?.description } == ["evicted"])
  var answers: [Int] = []
  for _ in 0..<10 {
    answers.append(try await phones[2].client.send(SessionRequest(method: "GET", path: "/x")).status)
  }
  #expect(answers.filter { $0 == 429 }.count == 3)
}

/// While the gateway's clock is behind its mark, every hello and every request in a session is refused 503
/// `clock_behind`, and no hello is recorded against replay.
@Test(.timeLimit(.minutes(1))) func aClockBehindItsMarkRefusesHellosAndRequests() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  let late = try scene.device(Fleet.laptop, carrier: InProcessGatewayCarrier(gateway.sessions))
  let recorded = try replayEntries(in: gateway.database)
  scene.clock.advance(by: -600)
  #expect(gateway.gateway.clock.refusalReason == "clock_behind")
  let response = try await phone.client.send(SessionRequest(method: "GET", path: "/model/routes"))
  #expect(response.status == 503)
  #expect(try JSONDecoder().decode([String: String].self, from: response.body) == ["reason": "clock_behind"])
  await #expect {
    _ = try await late.listing()
  } throws: { error in
    refusedReason(error) == "clock_behind"
  }
  #expect(try replayEntries(in: gateway.database) == recorded)
}

private func replayEntries(in database: Database) throws -> Int64 {
  try database.withConnection { connection in
    try #require(try connection.row("SELECT count(*) FROM replay_entries") { try $0.integer(0) })
  }
}

/// Past the roster's freshness bound, the listing is 503 `roster_stale` in a session already open, and no new
/// session opens: a hello is refused `session_unavailable`. The device's own checkpoint is newer, so only the
/// gateway's roster is past the bound.
@Test(.timeLimit(.minutes(1))) func pastTheRosterBoundNothingIsListedOrOpened() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound - 100))
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  scene.clock.advance(by: 101)
  #expect(try await phone.listing() == .failure(ListingRefusal(503, "roster_stale")))
  let hello = try SessionInitiator(
    identity: SessionIdentity(id: Fleet.laptop, key: scene.fleet.key(Fleet.laptop)),
    responder: GatewayScene.gateway, service: .model, roster: scene.roster,
    highestEpochSeen: scene.roster.document.epoch, clock: scene.clock
  ).hello
  #expect(throws: GatewayProblem.sessionUnavailable) { try gateway.sessions.open(hello, from: .direct) }
}

/// A roster that makes the gateway a worker ends every session, refuses new hellos `session_unavailable`, logs the
/// change and raises `gateway_not_serving` once; one that gives the grant back lets it serve again.
@Test(.timeLimit(.minutes(1))) func losingTheServingStandingEndsEverySession() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let carrier = InProcessGatewayCarrier(gateway.sessions)
  let phone = try scene.device(Fleet.phone, carrier: carrier)
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))

  let worker = try scene.changingGateway(of: scene.roster) {
    $0.bindings.append(GatewayScene.binding("worker"))
  }
  let suspended = try scene.changingGateway(of: worker) { $0.status = .suspended }
  for roster in [worker, suspended] {
    try gateway.roster.receive(
      DeliveredRosters(
        rosters: [roster.encoded], rosterVersion: roster.rosterVersion,
        checkpoint: try scene.fleet.checkpoint(of: roster)))
  }
  #expect(
    scene.log.entries("gateway_standing_changed").map { $0.metadata["standing"]?.description } == [
      "node_jobs_run_held", "not_active",
    ])
  #expect(scene.log.entries("gateway_not_serving").count == 1)
  #expect(
    scene.log.entries("session_closed").map { $0.metadata["reason"]?.description } == ["roster_entry_changed"]
  )
  // A device that holds the roster before the change still sends its hello, which the gateway refuses.
  let late = try scene.device(Fleet.laptop, carrier: carrier)
  await #expect {
    _ = try await late.listing()
  } throws: { error in
    refusedReason(error) == "session_unavailable"
  }

  let restored = try scene.changingGateway(of: suspended) { identity in
    identity.status = .active
    identity.bindings.removeAll { $0.role == "worker" }
  }
  try gateway.roster.receive(
    DeliveredRosters(
      rosters: [restored.encoded], rosterVersion: restored.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: restored)))
  #expect(scene.log.entries("gateway_standing_changed").last?.metadata["standing"]?.description == "serving")
  #expect(scene.log.entries("gateway_standing_changed").last?.level == .info)
  let again = try scene.device(
    Fleet.laptop, chain: [scene.fleet.roster, scene.roster, worker, suspended, restored], carrier: carrier)
  #expect(try await again.listing() == .success(["claude-opus", "local-small", "claude-haiku"]))
  #expect(scene.log.entries("gateway_not_serving").count == 1)
}
