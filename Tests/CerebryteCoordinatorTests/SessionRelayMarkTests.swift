import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// A hello through a relay is held only for an identity whose roster entry is marked `client`; any other is refused
// `relay_not_allowed` once its signatures verified, it was recorded against replay and it was charged
// (docs/spec/session.md, "Origin"). The test roster marks the laptop `client` (``SessionScene``) beside the `relay`
// record every mark needs; the phone, a client device, has no mark, and a node may carry only `route` and `push`.

private func store(
  _ scene: SessionScene, _ settings: SessionSettings = SessionSettings(), handshakesPerMinute: Int64? = nil,
  log: CapturedLog, interleaving: SessionStore.Interleaving = SessionStore.Interleaving()
) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  let limits = handshakesPerMinute.map { perMinute in
    var settings = RateLimitSettings()
    settings.handshakesPerMinute = perMinute
    // Monotonic time stands still, so a budget spent stays spent.
    return RateLimits(
      settings: settings, elapsed: { .zero }, metrics: instruments.metrics, alerts: instruments.alerts,
      logger: logger)
  }
  return SessionStore(
    settings: settings, clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: logger, frameFreshness: JobObjects.heartbeatFreshness,
    rateLimits: limits, interleaving: interleaving)
}

/// Gives `id` the relay mark `uses` in a new roster; nil takes its mark away.
private func mark(_ id: String, _ uses: [RelayUse]?, in scene: SessionScene) throws {
  try scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == id {
      document.identities[index].relay = uses
    }
  }
}

/// A whole handshake by `id` from `origin`: the client's open session.
private func openSession(
  _ sessions: SessionStore, _ scene: SessionScene, as id: String, from origin: RequestOrigin
) throws -> InitiatorSession {
  let handshake = try scene.initiator(as: id)
  let (session, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: origin))
  guard case .opened = try sessions.receive(finish, from: origin) else {
    throw SessionSceneError.unexpected("not opened")
  }
  return session
}

private func relayRefusals(_ sessions: SessionStore) -> Double? {
  sessions.metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "relay_not_allowed"])
}

/// An unmarked identity's hello through a relay is refused, after it is charged: nothing is held for it, its signer's
/// next hello is over a budget of one, and the refusal is counted and logged under its reason and peer.
@Test(.timeLimit(.minutes(1))) func aRelayHelloOfAnUnmarkedIdentityIsRefusedOnceCharged() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.pending = 1
  let sessions = store(scene, settings, handshakesPerMinute: 1, log: log)
  #expect(throws: SessionRefusal.relayNotAllowed) {
    try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .relay)
  }
  #expect(sessions.metrics.value(MetricCatalog.handshakesTotal, ["result": "refused"]) == 1)
  #expect(relayRefusals(sessions) == 1)
  let line = try #require(log.lines("session_refused").first)
  #expect(line["reason"]?.description == "relay_not_allowed")
  #expect(line["peer"]?.description == Fleet.phone)
  #expect(line["suppressed"] == nil)
  // Charged: the phone's next hello, a direct one, is over its budget.
  #expect(throws: SessionRefusal.rateLimited(retryAfterSeconds: 60)) {
    try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .direct)
  }
  // Nothing held: the one pending place is free for the laptop's hello, and nothing ended.
  _ = try openSession(sessions, scene, as: Fleet.laptop, from: .relay)
  #expect(log.closeReasons.isEmpty)
  #expect(log.lines("session_refused").count == 1)
}

/// Over HTTP the refusal is 403 `relay_not_allowed`, without `Retry-After`; the same identity's hello is answered
/// from the direct listener.
@Test(.timeLimit(.minutes(1))) func overTheAPIARelayHelloOfAnUnmarkedIdentityIs403() async throws {
  let scene = try await ServedScene()
  let served = try ServedFromBothOrigins(scene)
  try await served.test { client in
    let refused = try await arriving(on: .relay) {
      try await client.post("/sessions", try scene.initiator(as: Fleet.phone).hello)
    }
    #expect(refused.status == .forbidden)
    #expect(refused.problem?.reason == "relay_not_allowed")
    #expect(refused.headers[.retryAfter] == nil)
    let accepted = try await arriving(on: .direct) {
      try await client.post("/sessions", try scene.initiator(as: Fleet.phone).hello)
    }
    #expect(accepted.status == .ok)
  }
}

/// A hello whose origin no listener set is taken as a relay's, so an unmarked identity's is refused 403
/// `relay_not_allowed` as one through a relay is: the default fails closed, for the mark as for the origin.
@Test(.timeLimit(.minutes(1)))
func aHelloOfUnsetOriginFromAnUnmarkedIdentityIsRefusedAsARelays() async throws {
  let scene = try await ServedScene()
  let served = try ServedFromBothOrigins(scene)
  try await served.test { client in
    #expect(RequestOrigin.current == nil)
    let refused = try await client.post("/sessions", try scene.initiator(as: Fleet.phone).hello)
    #expect(refused.status == .forbidden)
    #expect(refused.problem?.reason == "relay_not_allowed")
  }
}

/// A node's `route` or `push` mark, or both, is no `client` mark: its hello through a relay is refused, and ends
/// none of its sessions to make room, though it is at its own limit.
@Test(.timeLimit(.minutes(1)), arguments: [[RelayUse.route], [.push], [.route, .push]])
func aRelayHelloMarkedOnlyRouteOrPushIsRefused(_ uses: [RelayUse]) throws {
  let scene = try SessionScene()
  try mark(Fleet.mac, uses, in: scene)
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 1
  let sessions = store(scene, settings, log: log)
  let held = try openSession(sessions, scene, as: Fleet.mac, from: .direct)
  #expect(throws: SessionRefusal.relayNotAllowed) {
    try sessions.open(try scene.initiator(as: Fleet.mac).hello, as: scene.identity, from: .relay)
  }
  #expect(log.closeReasons.isEmpty)
  #expect(sessions.activeCount == 1)
  guard
    case .request(_, let exchange) = try sessions.receive(
      try held.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  else { throw SessionSceneError.unexpected("no request") }
  #expect(exchange.peer == Fleet.mac)
  #expect(log.lines("session_refused").map { $0["peer"]?.description } == [Fleet.mac])
}

/// The mark is asked only of a hello through a relay: an unmarked identity's direct hello is held.
@Test(.timeLimit(.minutes(1))) func aDirectHelloOfAnUnmarkedIdentityIsHeld() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  _ = try openSession(sessions, scene, as: Fleet.phone, from: .direct)
  #expect(sessions.activeCount == 1)
  #expect(log.lines("session_refused").isEmpty)
  #expect(relayRefusals(sessions) == nil)
}

/// A hello that fails its own checks is refused through a relay for that reason, as from the direct listener: the
/// mark is never asked of a forged hello or a stranger's.
@Test(.timeLimit(.minutes(1))) func aForgedOrStrangersRelayHelloIsRefusedAsEver() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let trust = try scene.current
  for origin in [RequestOrigin.relay, .direct] {
    var forged = try scene.initiator(as: Fleet.phone).hello
    forged[forged.count - 1] ^= 1
    #expect(throws: SessionRefusal.handshake(.object(.invalidSignature))) {
      try sessions.open(forged, as: scene.identity, from: origin)
    }
    let stranger = try SessionInitiator(
      identity: SessionIdentity(id: "stranger", key: scene.fleet.key(Fleet.phone)),
      responder: SessionScene.coordinatorID, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen,
      clock: scene.clock)
    #expect(throws: SessionRefusal.handshake(.object(.unknownSigner))) {
      try sessions.open(stranger.hello, as: scene.identity, from: origin)
    }
  }
  #expect(relayRefusals(sessions) == nil)
  #expect(!log.lines("session_refused").contains { $0["reason"]?.description == "relay_not_allowed" })
}

/// Over its budget, an unmarked identity's relay hello is refused `rate_limited`: the budget comes first.
@Test(.timeLimit(.minutes(1))) func anUnmarkedRelayHelloOverItsBudgetIsRateLimited() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, handshakesPerMinute: 1, log: log)
  _ = try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .direct)
  #expect(throws: SessionRefusal.rateLimited(retryAfterSeconds: 60)) {
    try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .relay)
  }
  #expect(relayRefusals(sessions) == nil)
}

/// At capacity, an unmarked identity's relay hello is refused for capacity: the limits come first.
@Test(.timeLimit(.minutes(1))) func anUnmarkedRelayHelloAtCapacityIsRefusedForCapacity() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.pending = 1
  let sessions = store(scene, settings, log: log)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .relay)
  }
  #expect(relayRefusals(sessions) == nil)
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["capacity"])
}

/// A refused relay hello was recorded against replay: an exact copy is refused `replayed`, from either origin.
@Test(.timeLimit(.minutes(1))) func aCopyOfARefusedRelayHelloIsReplayed() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let hello = try scene.initiator(as: Fleet.phone).hello
  #expect(throws: SessionRefusal.relayNotAllowed) {
    try sessions.open(hello, as: scene.identity, from: .relay)
  }
  for origin in [RequestOrigin.relay, .direct] {
    #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
      try sessions.open(hello, as: scene.identity, from: origin)
    }
  }
  #expect(relayRefusals(sessions) == 1)
}

/// Each refusal is logged, never windowed, and feeds `session_handshake_refusals` as any refused hello does.
@Test(.timeLimit(.minutes(1))) func everyRelayRefusalIsLoggedAndCountsTowardTheRefusalAlert() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.refusalAlertThreshold = 5
  settings.refusalAlertWindowSeconds = 60
  settings.perIdentity = 16
  let sessions = store(scene, settings, log: log)
  func refuse() {
    #expect(throws: SessionRefusal.relayNotAllowed) {
      try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .relay)
    }
  }
  for _ in 0..<5 { refuse() }
  #expect(log.lines("session_handshake_refusals").isEmpty)
  refuse()
  let raised = try #require(log.lines("session_handshake_refusals").first)
  #expect(raised["threshold"]?.description == "5")
  let lines = log.lines("session_refused")
  #expect(lines.count == 6)
  #expect(lines.allSatisfy { $0["reason"]?.description == "relay_not_allowed" && $0["suppressed"] == nil })
  #expect(sessions.metrics.value(MetricCatalog.handshakesTotal, ["result": "refused"]) == 6)
  #expect(relayRefusals(sessions) == 6)
}

/// Whatever mark the roster takes for an identity, its hello through a relay is held only when the mark has
/// `client`, and refused `relay_not_allowed` otherwise; its direct hello is held either way.
@Test(.timeLimit(.minutes(1))) func noRelayHelloIsHeldForAnIdentityNotMarkedClient() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.total = 4_096
  settings.pending = 4_096
  let sessions = store(scene, settings, log: log)
  // Every mark: none, and each non-empty list of uses in order.
  let marks: [[RelayUse]?] =
    [nil]
    + (1..<(1 << RelayUse.allCases.count)).map { bits in
      RelayUse.allCases.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element)
    }
  let initiators = try scene.current.roster.document.identities.map(\.id).filter {
    $0 != SessionScene.coordinatorID
  }
  var tried: [RelayUse: Int] = [:]
  var refusedMarks = 0
  for id in initiators {
    for uses in marks {
      do {
        try mark(id, uses, in: scene)
      } catch {
        refusedMarks += 1  // A mark the roster refuses for the identity's kind: no roster can hold it.
        continue
      }
      for use in uses ?? [] { tried[use, default: 0] += 1 }
      _ = try sessions.open(try scene.initiator(as: id).hello, as: scene.identity, from: .direct)
      let relayed = try scene.initiator(as: id).hello
      if uses?.contains(.client) == true {
        _ = try sessions.open(relayed, as: scene.identity, from: .relay)
      } else {
        #expect(throws: SessionRefusal.relayNotAllowed, "\(id) \(uses ?? [])") {
          try sessions.open(relayed, as: scene.identity, from: .relay)
        }
      }
    }
  }
  // Each use was tried on some identity, and the roster refused some marks.
  #expect(Set(tried.keys) == Set(RelayUse.allCases))
  #expect(refusedMarks > 0)
}

/// Taking an identity's `client` mark away in a new roster ends its relayed session as `roster_entry_changed`, as any
/// change to its entry does.
@Test(.timeLimit(.minutes(1))) func takingTheClientMarkAwayEndsARelayedSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene, as: Fleet.laptop, from: .relay)
  try mark(Fleet.laptop, nil, in: scene)
  sessions.sweep()
  #expect(log.closeReasons == ["roster_entry_changed"])
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: .relay)
  }
}

/// The mark is read from the roster the hello was checked under: one taken away after the check leaves the hello held,
/// and the session ends at its finish as `roster_entry_changed`, as any change to its peer's entry ends it. Its finish
/// is answered as one of no session, and nothing opens.
@Test(.timeLimit(.minutes(1))) func aClientMarkTakenAwayAsARelayHelloIsCheckedEndsItsSessionAtTheFinish()
  throws
{
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(
    scene, log: log,
    interleaving: SessionStore.Interleaving(afterHelloChecked: { try? mark(Fleet.laptop, nil, in: scene) }))
  let handshake = try scene.initiator()
  let (_, finish) = try handshake.accept(try sessions.open(handshake.hello, as: scene.identity, from: .relay))
  #expect(try scene.current.roster.document.identities.first { $0.id == Fleet.laptop }?.relay == nil)
  #expect(log.closeReasons.isEmpty)
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(finish, from: .relay) }
  #expect(log.closeReasons == ["roster_entry_changed"])
  #expect(log.lines("session_opened").isEmpty)
  #expect(sessions.activeCount == 0)
}
