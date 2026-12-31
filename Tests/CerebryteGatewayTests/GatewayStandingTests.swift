import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// The gateway's standing while it runs: no session held while it is not serving, however the rosters it adopts and
// the time interleave with its sessions (docs/spec/gateway.md, "The gateway node").

/// A hello that passed the standing check while a roster making the gateway a worker was adopted, before the table
/// held it, is refused and its session ended: none opens, and the table holds none. Its signatures verified and it was
/// recorded, so its refusal is logged with its peer and counted.
@Test(.timeLimit(.minutes(1))) func aHelloTakenWhileARosterEndsTheStandingOpensNoSession() async throws {
  let scene = try GatewayScene()
  let worker = try scene.changingGateway(of: scene.roster) {
    $0.bindings.append(GatewayScene.binding("worker"))
  }
  let delivery = DeliveredRosters(
    rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
    checkpoint: try scene.fleet.checkpoint(of: worker))
  let adopting = Mutex<GatewayRoster?>(nil)
  let interleaving = GatewaySessions.Interleaving(afterStandingChecked: {
    if let roster = adopting.withLock({ $0.take() }) { _ = try? roster.receive(delivery) }
  })
  let gateway = try scene.gateway(on: try scene.enrolled(), interleaving: interleaving)
  adopting.withLock { $0 = gateway.roster }
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  await #expect {
    _ = try await phone.listing()
  } throws: { error in
    refusedReason(error) == "session_unavailable"
  }
  #expect(gateway.roster.held.head.rosterVersion == 3)
  #expect(gateway.metrics.series(MetricCatalog.handshakesTotal)[["result": "opened"]] == nil)
  // Its session ended pending with every other, so the table counts it unfinished, once.
  #expect(gateway.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 1])
  // The gateway's line, not the device's own, which names its service: logged as one refused after its
  // signatures, every time, so with no count of lines suppressed.
  let refusals = scene.log.entries("session_refused").filter { $0.metadata["service"] == nil }
  #expect(
    refusals.map { [$0.metadata["reason"]?.description, $0.metadata["peer"]?.description] } == [
      ["session_unavailable", Fleet.phone]
    ])
  #expect(refusals.first?.metadata["suppressed"] == nil)
  #expect((gateway.metrics.series(MetricCatalog.sessionsActive)[[:]] ?? 0) == 0)
  #expect(scene.log.entries("gateway_not_serving").count == 1)
  // Swept while not serving, the table still holds none, and logs no change again.
  gateway.sessions.sweep()
  #expect(scene.log.entries("gateway_standing_changed").count == 1)
}

/// A request that passed the standing check while a roster making the gateway a worker was adopted, before its
/// handler answered and before the adoption's sweep ended the sessions, is answered 503 `session_unavailable`, not
/// listed, and every session ends.
@Test(.timeLimit(.minutes(1))) func aRequestJudgedBeforeARosterEndsTheStandingIsNotAnswered() async throws {
  let scene = try GatewayScene()
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  let delivery = DeliveredRosters(
    rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
    checkpoint: try scene.fleet.checkpoint(of: worker))
  let adopting = Mutex<GatewayRoster?>(nil)
  let interleaving = GatewaySessions.Interleaving(afterRequestJudged: {
    if let roster = adopting.withLock({ $0.take() }) { _ = try? roster.receive(delivery) }
  })
  let gateway = try scene.gateway(on: try scene.enrolled(), interleaving: interleaving)
  // The adoption's sweep has not run by the time the handler answers.
  gateway.roster.onAdoption { _ in }
  adopting.withLock { $0 = gateway.roster }
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .failure(ListingRefusal(503, "session_unavailable")))
  #expect(gateway.roster.held.head.rosterVersion == worker.rosterVersion)
  #expect(gateway.metrics.series(MetricCatalog.sessionsActive)[[:]] == 0)
  #expect(
    scene.log.entries("session_closed").map { $0.metadata["reason"]?.description } == ["roster_entry_changed"]
  )
}

/// A request in an open session after the gateway's `model-gateway` binding expired, before any sweep, is answered
/// 503 `session_unavailable`, and its session ends. The device's clock is behind the gateway's, so it still takes the
/// gateway as serving and sends the request.
@Test(.timeLimit(.minutes(1))) func aRequestAfterTheServingBindingExpiresIsUnavailable() async throws {
  let scene = try GatewayScene()
  let expires = scene.clock.unixSeconds + 30
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: expires)]
  }
  let chain = [scene.fleet.roster, scene.roster, expiring]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(
    Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions),
    clock: ManualClock(scene.clock.unixSeconds))
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  #expect(gateway.metrics.series(MetricCatalog.sessionsActive)[[:]] == 1)
  let told = Mutex<[GatewayStanding]>([])
  gateway.sessions.observeStanding { standing, _ in told.withLock { $0.append(standing) } }

  scene.clock.advance(by: 60)
  let outcome: String?
  do {
    switch try await phone.listing() {
    case .success: outcome = "listed"
    case .failure(let refusal): outcome = "\(refusal.status) \(refusal.reason)"
    }
  } catch {
    outcome = refusedReason(error).map { "refused \($0)" }
  }
  #expect(outcome == "503 session_unavailable")
  #expect(told.withLock { $0 } == [.modelServeNotHeld])
  #expect(
    scene.log.entries("gateway_standing_changed").map { $0.metadata["standing"]?.description } == [
      "node_model_serve_not_held"
    ])
  #expect(
    scene.log.entries("session_closed").filter { $0.metadata["service"] == nil }
      .map { $0.metadata["reason"]?.description } == ["roster_entry_changed"])
  #expect(gateway.metrics.series(MetricCatalog.sessionsActive)[[:]] == 0)
}

/// A change of the standing judged as a request is answered is told once, even when the request's session ended while
/// its handler ran, so the table does not send the answer: here the session ends, and the binding expires, after the
/// request was judged serving.
@Test(.timeLimit(.minutes(1))) func leavingServingAtARequestWhoseSessionEndedIsToldOnce() async throws {
  let scene = try GatewayScene()
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 30)]
  }
  let chain = [scene.fleet.roster, scene.roster, expiring]
  let ending = Mutex<(@Sendable () -> Void)?>(nil)
  var interleaving = GatewaySessions.Interleaving()
  interleaving.afterRequestJudged = { ending.withLock { $0.take() }?() }
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), interleaving: interleaving)
  let phone = try scene.device(
    Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions),
    clock: ManualClock(scene.clock.unixSeconds))
  #expect(try await phone.listing().isSuccess)
  let told = Mutex<[GatewayStanding]>([])
  gateway.sessions.observeStanding { standing, _ in told.withLock { $0.append(standing) } }

  let (store, clock) = (gateway.sessions.store, scene.clock)
  ending.withLock {
    $0 = {
      store.closeAll(.shutdown)
      clock.advance(by: 60)
    }
  }
  let outcome: String?
  do {
    switch try await phone.listing() {
    case .success: outcome = "listed"
    case .failure(let refusal): outcome = "\(refusal.status) \(refusal.reason)"
    }
  } catch {
    outcome = refusedReason(error).map { "refused \($0)" }
  }
  // The answer is not sent: the device, told `session_unknown`, opens a session again, which the gateway refuses.
  #expect(outcome == "refused session_unavailable")
  #expect(ending.withLock { $0 == nil })
  #expect(told.withLock { $0 } == [.modelServeNotHeld])
  #expect(
    scene.log.entries("session_closed").filter { $0.metadata["service"] == nil }
      .map { $0.metadata["reason"]?.description } == ["shutdown"])
}

/// A roster that lists the gateway's id with another key, its key rotated, does not let it serve: a running gateway
/// ends its sessions, and one stopped does not start again.
@Test(.timeLimit(.minutes(1))) func aRotatedKeyEndsTheStanding() async throws {
  let scene = try GatewayScene()
  let rotatedKey = try SoftwareCompositeSigningKey()
  #expect(
    GatewayStanding(
      of: GatewayScene.gateway, key: scene.gatewayKey.publicKey.rawRepresentation, in: scene.roster,
      on: scene.clock) == .serving)
  let rotated = try scene.changingGateway(of: scene.roster) { identity in
    identity.identityKey = RosterPublicKey(
      publicKey: rotatedKey.publicKey.rawRepresentation, protection: identity.identityKey.protection)
  }
  #expect(
    GatewayStanding(
      of: GatewayScene.gateway, key: scene.gatewayKey.publicKey.rawRepresentation, in: rotated,
      on: scene.clock) == .keyRotated)
  #expect(GatewayStanding.keyRotated.rawValue == "key_rotated")

  let database = try scene.enrolled()
  let gateway = try scene.gateway(on: database)
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  try gateway.roster.receive(
    DeliveredRosters(
      rosters: [rotated.encoded], rosterVersion: rotated.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: rotated)))
  #expect(
    scene.log.entries("gateway_standing_changed").last?.metadata["standing"]?.description == "key_rotated")
  #expect(scene.log.entries("gateway_not_serving").count == 1)
  #expect(gateway.metrics.series(MetricCatalog.sessionsActive)[[:]] == 0)
}

/// Every reason `gateway_start_refused` can log is in the documented table of start refusals, and nothing else is.
@Test(.timeLimit(.minutes(1))) func everyStartRefusalIsDocumented() throws {
  let errors: [GatewayStartupError] =
    [
      .productionTrust, .trust(.missing(path: "")), .storage(.notADirectory(path: "")), .clock(""),
      .enrollment(.malformed(path: "")), .identity(.notEnrolled), .identity(.keyNotPinned),
      .identity(.storage("")), .adoption(""), .roster(RosterLoadError(version: nil, reason: .unreadable)),
      .setting(GatewaySettingOutOfRange(name: "", value: 0, range: 0...0)), .handlers(""),
      .credential(.missing), .credential(.unreadable(detail: "")), .coreDumps(errno: 0), .networkDiagnostics,
      .deterministicHashing, .metricsListener(""),
    ] + GatewayStanding.allCases.filter { $0 != .serving }.map { .standing($0) }
  // A case added to the error is a compile error here until it is listed above.
  for error in errors {
    switch error {
    case .productionTrust, .trust, .storage, .clock, .enrollment, .identity, .adoption, .stopped, .roster,
      .standing, .setting, .handlers, .credential, .coreDumps, .networkDiagnostics, .deterministicHashing,
      .metricsListener:
      break
    }
  }
  // `stopped` ends the run quietly, and the command adds the routes file's refusal.
  let logged = Set(errors.map(\.reason)).union(["routes_refused"])
  let text = try String(contentsOf: repositoryFile("docs/operations.md"), encoding: .utf8)
  var documented: Set<String> = []
  var inTable = false
  for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
    if line.hasPrefix("| Start refusal |") {
      inTable = true
      continue
    }
    guard inTable, line.hasPrefix("|") else {
      inTable = false
      continue
    }
    let first = line.split(separator: "|").first.map(String.init) ?? ""
    for token in first.split(separator: "`").enumerated() where token.offset % 2 == 1 {
      documented.insert(String(token.element))
    }
  }
  #expect(documented == logged)
}

/// A finish that arrives once the gateway's `model-gateway` binding expired, after its hello was taken and before
/// any sweep, opens a session that ends at once, and is refused `session_unavailable`: the table holds none after it.
@Test(.timeLimit(.minutes(1))) func aFinishAfterTheServingBindingExpiresHoldsNoSession() async throws {
  let scene = try GatewayScene()
  // Within the pending session's own limit, so only the binding ends it.
  let expires = scene.clock.unixSeconds + 2
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: expires)]
  }
  let chain = [scene.fleet.roster, scene.roster, expiring]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let (clock, metrics) = (scene.clock, gateway.metrics)
  let held = Mutex<[Double?]>([])
  let answers = Mutex<[String]>([])
  let carrier = SteppingCarrier(
    InProcessGatewayCarrier(gateway.sessions), afterOpen: { clock.advance(by: 5) },
    afterExchange: { answer in
      held.withLock { $0.append(metrics.series(MetricCatalog.sessionsActive)[[:]]) }
      let outcome =
        switch answer {
        case .answer: "answered"
        case .refused(let problem): problem.reason
        }
      answers.withLock { $0.append(outcome) }
    })
  let phone = try scene.device(
    Fleet.phone, chain: chain, carrier: carrier, clock: ManualClock(scene.clock.unixSeconds))
  await #expect {
    _ = try await phone.listing()
  } throws: { error in
    refusedReason(error) == "session_unavailable"
  }
  #expect(held.withLock { $0.first } == 0)
  // The finish itself is refused, not answered as a finish.
  #expect(answers.withLock { $0.first } == "session_unavailable")
  #expect(
    scene.log.entries("gateway_standing_changed").map { $0.metadata["standing"]?.description } == [
      "node_model_serve_not_held"
    ])
}

/// Carries a device's session to the gateway's table, running `afterOpen` once each hello is answered and
/// `afterExchange` with each frame's answer.
private final class SteppingCarrier: SessionCarrier {
  let inner: InProcessGatewayCarrier
  let afterOpen: @Sendable () -> Void
  let afterExchange: @Sendable (CarrierAnswer<Data?>) -> Void

  init(
    _ inner: InProcessGatewayCarrier, afterOpen: @escaping @Sendable () -> Void,
    afterExchange: @escaping @Sendable (CarrierAnswer<Data?>) -> Void
  ) {
    self.inner = inner
    self.afterOpen = afterOpen
    self.afterExchange = afterExchange
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await inner.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await inner.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    defer { afterOpen() }
    return try await inner.open(hello)
  }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    let answer = try await inner.exchange(frame)
    afterExchange(answer)
    return answer
  }
}
