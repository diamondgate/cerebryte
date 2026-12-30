import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteSession
@testable import CerebryteSessionServer

// The routed sessions the coordinator's table holds for a model gateway (docs/spec/session.md, "Routed sessions"):
// their hello's checks, their place among the coordinator's own sessions under every limit, the ends the coordinator
// makes of them and tells the gateway of, and the checks of their frames before they are forwarded.

/// The gateway the scene's roster serves through: a node bound to `model-gateway`.
private let gateway = Fleet.linux

/// The scene, its roster binding ``gateway`` to the `model-gateway` role, and marking it `serve` when asked.
private func routedScene(serveMark: Bool = false, servingUntil: Int64? = nil) throws -> SessionScene {
  let scene = try SessionScene()
  try scene.adopt { document in
    document.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
    for index in document.identities.indices where document.identities[index].id == gateway {
      document.identities[index].bindings = [
        RoleBinding(role: "model-gateway", scope: nil, expires: servingUntil)
      ]
      if serveMark { document.identities[index].relay = [.serve] }
    }
  }
  return scene
}

/// What the store was given to tell the gateways.
private final class RoutedEnds: Sendable {
  private let held = Mutex<[RoutedEnd]>([])
  var all: [RoutedEnd] { held.withLock { $0 } }
  func record(_ ends: [RoutedEnd]) { held.withLock { $0 += ends } }
}

/// The monotonic clock a test moves itself.
private final class Elapsed: Sendable {
  private let now = Mutex(Duration.seconds(1_000))
  var reading: Duration { now.withLock { $0 } }
  func advance(by duration: Duration) { now.withLock { $0 += duration } }
}

private func store(
  _ scene: SessionScene, _ settings: SessionSettings = SessionSettings(),
  link: LinkSettings = LinkSettings(), log: CapturedLog, ends: RoutedEnds = RoutedEnds(),
  replayStore: any ReplayStore = InMemoryReplayStore(), elapsed: Elapsed = Elapsed(),
  rateLimits: RateLimitSettings? = nil, linked: @escaping @Sendable (String) -> Bool = { _ in true },
  roster read: (@Sendable () -> RosterHolder.Trust?)? = nil
) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  return SessionStore(
    settings: settings, clock: scene.clock, signingClock: scene.clock, roster: read ?? { roster.current },
    replayStore: replayStore, metrics: instruments.metrics, alerts: instruments.alerts, logger: logger,
    frameFreshness: JobObjects.heartbeatFreshness,
    linkSettings: link,
    rateLimits: rateLimits.map {
      RateLimits(
        settings: $0, elapsed: { elapsed.reading }, metrics: instruments.metrics, alerts: instruments.alerts,
        logger: logger)
    },
    elapsed: { elapsed.reading }, routedEnded: ends.record, holdsLink: linked)
}

/// A handshake by `id` toward ``gateway``, or `responder`, for the model service, under the current roster.
private func routedInitiator(
  _ scene: SessionScene, as id: String = Fleet.laptop, to responder: String = gateway
) throws -> SessionInitiator {
  let trust = try scene.current
  return try SessionInitiator(
    identity: SessionIdentity(id: id, key: scene.fleet.key(id)), responder: responder, service: .model,
    roster: trust.roster, highestEpochSeen: trust.highestEpochSeen, clock: scene.clock)
}

/// Holds a routed hello by `id` and forwards it as link request `requestID`: the session awaiting its accept.
@discardableResult
private func forwarded(
  _ store: SessionStore, _ scene: SessionScene, as id: String = Fleet.laptop, requestID: UInt64 = 7,
  from origin: RequestOrigin = .direct
) throws -> RoutedHello {
  let hello = try store.openRouted(
    try routedInitiator(scene, as: id).hello, as: SessionScene.coordinatorID, from: origin)
  #expect(store.routedHelloForwarded(hello.sessionID, requestID: requestID))
  return hello
}

/// The alerts raised as `token`.
private func alerts(_ log: CapturedLog, _ token: String) -> [Logger.Metadata] {
  log.lines(token).filter { $0["alert"]?.description == "true" }
}

/// A frame of `type` and `counter` for session `id`, laid out as a session's, with a ciphertext of `buckets` buckets
/// of `fill` the coordinator never opens.
private func frame(
  _ type: FrameType, _ id: SessionID, counter: UInt32, buckets: Int = 1, fill: UInt8 = 0xA5
) -> Data {
  var bytes = Data([0, 1, type.rawValue]) + id.bytes
  func append<T: FixedWidthInteger>(_ value: T) {
    withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
  }
  func appendLong(_ data: Data) {
    append(UInt32(data.count))
    bytes += data
  }
  append(counter)
  if type == .finish { appendLong(Data(repeating: 0x5A, count: SealedBox.encapsulationCount)) }
  appendLong(Data(repeating: fill, count: buckets * SealedBox.bucketCount + SealedBox.tagCount))
  return bytes
}

/// A routed session the gateway accepted and whose finish it acknowledged: open, at counter 1 toward the gateway.
@discardableResult
private func openRouted(
  _ store: SessionStore, _ scene: SessionScene, as id: String = Fleet.laptop, requestID: UInt64 = 7
) throws -> SessionID {
  let hello = try forwarded(store, scene, as: id, requestID: requestID)
  #expect(store.routedAccepted(hello.sessionID))
  let finish = try store.admitRouted(frame(.finish, hello.sessionID, counter: 0), from: .direct)
  try store.settleRouted(finish, opened: true)
  return hello.sessionID
}

// MARK: Hellos

/// A routed hello is checked, recorded and held awaiting its gateway's accept; the coordinator makes and signs
/// nothing for it, and counts it only once it ends or opens.
@Test(.timeLimit(.minutes(1))) func aRoutedHelloIsHeldAwaitingItsAccept() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let replay = InMemoryReplayStore()
  let sessions = store(scene, log: log, replayStore: replay)
  let initiator = try routedInitiator(scene)
  let hello = try sessions.openRouted(initiator.hello, as: SessionScene.coordinatorID, from: .direct)
  #expect(
    hello
      == RoutedHello(
        hello: initiator.hello, sessionID: initiator.sessionID, initiator: Fleet.laptop, responder: gateway))
  #expect(replay.count == 1)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal).isEmpty)
  #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
    try sessions.openRouted(initiator.hello, as: SessionScene.coordinatorID, from: .direct)
  }
  // Its own sessions are untouched: a frame naming the routed session through the coordinator's path finds none.
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(frame(.finish, hello.sessionID, counter: 0), from: .direct)
  }
}

/// The coordinator answers its own sessions as `coordinator` alone, so a routed hello addressed to its roster id is
/// refused before anything is recorded.
@Test(.timeLimit(.minutes(1))) func aRoutedHelloToTheCoordinatorsOwnIDIsTheWrongAudience() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let replay = InMemoryReplayStore()
  let sessions = store(scene, log: log, replayStore: replay)
  #expect(throws: SessionRefusal.handshake(.object(.wrongAudience))) {
    try sessions.openRouted(
      try routedInitiator(scene, to: SessionScene.coordinatorID).hello, as: SessionScene.coordinatorID,
      from: .direct)
  }
  #expect(replay.count == 0)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "refused"]: 1])
}

/// A hello to a node that does not serve is refused only once it is recorded and charged, so a copy is a replay and
/// the refusal is logged every time, under its signer.
@Test(.timeLimit(.minutes(1))) func aHelloToAResponderThatDoesNotServeIsRecordedAndChargedFirst() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  var budget = RateLimitSettings()
  budget.handshakesPerMinute = 2
  let sessions = store(scene, log: log, rateLimits: budget)
  for _ in 0..<2 {
    let hello = try routedInitiator(scene, to: Fleet.mac).hello
    #expect(throws: SessionRefusal.handshake(.responderNotServing)) {
      try sessions.openRouted(hello, as: SessionScene.coordinatorID, from: .direct)
    }
    #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
      try sessions.openRouted(hello, as: SessionScene.coordinatorID, from: .direct)
    }
  }
  let refusals = log.lines("session_refused").filter { $0["reason"]?.description == "responder_not_serving" }
  #expect(refusals.count == 2)
  #expect(refusals.allSatisfy { $0["peer"]?.description == Fleet.laptop })
  // The budget was spent on the two refused hellos: a hello to the gateway is over it.
  #expect(throws: SessionRefusal.rateLimited(retryAfterSeconds: 30)) {
    try sessions.openRouted(try routedInitiator(scene).hello, as: SessionScene.coordinatorID, from: .direct)
  }
  #expect(
    sessions.metrics.series(MetricCatalog.envelopeRejectsTotal)[["reason": "responder_not_serving"]] == 2)
}

/// Through a relay, a routed hello needs its initiator marked `client` and its responder marked `serve`.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aRelayedRoutedHelloNeedsBothRelayMarks(serveMark: Bool) throws {
  let scene = try routedScene(serveMark: serveMark)
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  // The laptop is marked `client`; the agent is not.
  let unmarked = try routedInitiator(scene, as: Fleet.agent).hello
  #expect(throws: SessionRefusal.relayNotAllowed) {
    try sessions.openRouted(unmarked, as: SessionScene.coordinatorID, from: .relay)
  }
  let marked = try routedInitiator(scene).hello
  if serveMark {
    _ = try sessions.openRouted(marked, as: SessionScene.coordinatorID, from: .relay)
  } else {
    #expect(throws: SessionRefusal.relayNotAllowed) {
      try sessions.openRouted(marked, as: SessionScene.coordinatorID, from: .relay)
    }
  }
  // Direct, no mark is needed.
  _ = try sessions.openRouted(
    try routedInitiator(scene, as: Fleet.agent).hello, as: SessionScene.coordinatorID, from: .direct)
}

// MARK: Limits

/// Routed sessions take the places of the coordinator's own pending and total limits, and a hello refused at one ends
/// nothing.
@Test(.timeLimit(.minutes(1))) func routedSessionsCountTowardThePendingAndTotalLimits() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 16
  settings.pending = 8
  let sessions = store(scene, settings, log: log)
  for _ in 0..<8 { try forwarded(sessions, scene) }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.openRouted(try routedInitiator(scene).hello, as: SessionScene.coordinatorID, from: .direct)
  }
  #expect(log.closeReasons.isEmpty)

  var total = SessionSettings()
  total.perIdentity = 16
  total.total = 16
  let full = store(scene, total, log: log)
  for _ in 0..<8 { try openRouted(full, scene) }
  // Another identity's, so the laptop's hello is below its own limit and evicts nothing to make room.
  for _ in 0..<8 {
    _ = try full.open(try scene.initiator(as: Fleet.agent).hello, as: scene.identity, from: .direct)
  }
  #expect(throws: SessionRefusal.capacity) {
    try full.openRouted(try routedInitiator(scene).hello, as: SessionScene.coordinatorID, from: .direct)
  }
  #expect(
    alerts(log, "session_capacity_reached").map { $0["limit"]?.description } == [
      "sessions_pending", "sessions_total",
    ])
}

/// An identity's routed sessions and its sessions with the coordinator share its `sessions_per_identity`, and a hello
/// of either kind at the limit ends its oldest pending session of either kind first. A routed one forwarded is told
/// to its gateway, under the request id of its hello.
@Test(.timeLimit(.minutes(1))) func sessionsPerIdentityCountsRoutedSessionsAndMayEvictThem() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.perIdentity = 2
  let sessions = store(scene, settings, log: log, ends: ends)
  let routed = try forwarded(sessions, scene, requestID: 41)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  #expect(log.closeReasons == ["evicted"])
  #expect(
    ends.all == [
      RoutedEnd(sessionID: routed.sessionID, responder: gateway, requestID: 41, reason: .evicted, tickets: [])
    ])

  // A routed hello at the limit ends the identity's oldest pending session, the coordinator's own.
  _ = try forwarded(sessions, scene, requestID: 42)
  #expect(log.closeReasons == ["evicted", "evicted"])
  #expect(ends.all.count == 1)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 2])
}

/// A routed session whose hello was never forwarded ends with no `ended`, which would need its request id.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionNeverForwardedEndsWithNoEnded() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.perIdentity = 2
  let sessions = store(scene, settings, log: log, ends: ends)
  let hello = try sessions.openRouted(
    try routedInitiator(scene).hello, as: SessionScene.coordinatorID, from: .direct)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  #expect(log.closeReasons == ["evicted"])
  #expect(
    ends.all == [
      RoutedEnd(sessionID: hello.sessionID, responder: gateway, requestID: nil, reason: nil, tickets: [])
    ])
  #expect(!sessions.routedHelloForwarded(hello.sessionID, requestID: 1))
}

/// The request id an `ended` carries is that of the hello, the first time it was forwarded.
@Test(.timeLimit(.minutes(1))) func anEndedCarriesTheRequestIDTheHelloWasFirstForwardedWith() throws {
  let scene = try routedScene()
  let ends = RoutedEnds()
  let sessions = store(scene, log: CapturedLog(), ends: ends)
  let hello = try forwarded(sessions, scene, requestID: 9)
  #expect(sessions.routedHelloForwarded(hello.sessionID, requestID: 10))
  sessions.closeAll(.clockReset)
  #expect(ends.all.map(\.requestID) == [9])
}

// MARK: Ends

/// Each end the coordinator makes of a routed session it tells the gateway of, under the link's name for it; it tells
/// nothing of a pending session's expiry, which the gateway's own wait ends, or of its own stop.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsEndsOfARoutedSessionAreTheLinksReasons() {
  let expected: [SessionCloseReason: LinkEndReason?] = [
    .idle: .idle, .maximumAge: .aged, .rosterEntryChanged: .rosterChanged, .epochChanged: .rosterChanged,
    .evicted: .evicted, .clockReset: .clockReset, .pendingExpired: nil, .peerClosed: nil, .frameRejected: nil,
    .frameLimit: nil, .sealingFailed: nil, .shutdown: nil, .exchangeAbandoned: nil,
    .responderNotServing: .rosterChanged, .responderEnded: nil, .answerLost: .answerLost, .linkClosed: nil,
    .listenerEnded: nil,
  ]
  #expect(Set(expected.keys) == Set(SessionCloseReason.allCases))
  for (reason, end) in expected { #expect(reason.routedEnd == end, "\(reason)") }
}

@Test(.timeLimit(.minutes(1))) func anIdleRoutedSessionIsSweptAndToldIdle() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  let sessions = store(scene, settings, log: log, ends: ends)
  let id = try openRouted(sessions, scene)
  scene.clock.advance(by: 60)
  sessions.sweep()
  #expect(ends.all.isEmpty)
  scene.clock.advance(by: 1)
  sessions.sweep()
  #expect(log.closeReasons == ["idle"])
  #expect(
    ends.all == [RoutedEnd(sessionID: id, responder: gateway, requestID: 7, reason: .idle, tickets: [])])
}

/// A frame in flight keeps a routed session from being idle; its maximum age still ends it.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionWithAFrameInFlightIsNotIdleButAges() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  settings.maximumAgeSeconds = 300
  let sessions = store(scene, settings, log: log, ends: ends)
  let id = try openRouted(sessions, scene)
  _ = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  scene.clock.advance(by: 300)
  sessions.sweep()
  #expect(ends.all.isEmpty)
  scene.clock.advance(by: 1)
  sessions.sweep()
  #expect(log.closeReasons == ["max_age"])
  #expect(ends.all.map(\.reason) == [.aged])
}

/// A change to the initiator's roster entry, or a new epoch, ends its routed sessions, told to the gateway as
/// `roster_changed`, pending ones included.
@Test(.timeLimit(.minutes(1))) func aRosterChangeEndsRoutedSessionsAsRosterChanged() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  try openRouted(sessions, scene, requestID: 1)
  try forwarded(sessions, scene, as: Fleet.agent, requestID: 2)
  try scene.set(Fleet.laptop, to: .suspended)
  sessions.sweep()
  #expect(log.closeReasons == ["roster_entry_changed"])
  try scene.adopt { $0.epoch += 1 }
  sessions.sweep()
  #expect(log.closeReasons == ["roster_entry_changed", "epoch_changed"])
  #expect(ends.all.map(\.reason) == [.rosterChanged, .rosterChanged])
  #expect(ends.all.map(\.requestID) == [1, 2])
}

/// A gateway's link closed as it may no longer serve ends every routed session it answers, pending ones included, and
/// only those: each told to it as `roster_changed`, under its own reason here.
@Test(.timeLimit(.minutes(1))) func aGatewayWhoseLinkIsClosedForTheRosterHasItsRoutedSessionsEnded() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  try openRouted(sessions, scene, requestID: 1)
  try forwarded(sessions, scene, as: Fleet.agent, requestID: 2)
  sessions.sweepRouted(to: gateway)
  #expect(ends.all.isEmpty)
  try scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == gateway {
      document.identities[index].status = .suspended
    }
  }
  sessions.sweepRouted(to: Fleet.mac)
  #expect(ends.all.isEmpty)
  sessions.sweepRouted(to: gateway)
  #expect(log.closeReasons == ["roster_entry_changed", "roster_entry_changed"])
  #expect(Set(ends.all.map(\.requestID)) == [1, 2])
  #expect(ends.all.allSatisfy { $0.reason == .rosterChanged && $0.responder == gateway })
  #expect(sessions.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  sessions.sweepRouted(to: gateway)
  #expect(ends.all.count == 2)
}

/// A gateway's link closed as the roster gave it a new identity key ends only its routed sessions opened under its
/// old entry: one opened since, under the new key, goes on, as over a link signed in with that key.
@Test(.timeLimit(.minutes(1))) func aLinkClosedForANewKeyEndsOnlyTheSessionsOpenedUnderTheOldOne() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  let old = try openRouted(sessions, scene, requestID: 1)
  let rotated = try SoftwareCompositeSigningKey()
  try scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == gateway {
      document.identities[index].identityKey.publicKey = rotated.publicKey.rawRepresentation
    }
  }
  let new = try forwarded(sessions, scene, as: Fleet.agent, requestID: 2).sessionID
  sessions.sweepRouted(to: gateway)
  #expect(ends.all.map(\.sessionID) == [old])
  #expect(log.closeReasons == ["roster_entry_changed"])
  #expect(sessions.routedAccepted(new))
}

/// A routed session ends once its responder's roster entry is not the one its hello was checked under, a binding
/// taken away, a revocation or a new identity key: by the sweep, with no link involved, told as `roster_changed`.
@Test(.timeLimit(.minutes(1)), arguments: ["unbound", "revoked", "rotated"])
func aRoutedSessionEndsOnceItsRespondersEntryChanges(change: String) throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  try openRouted(sessions, scene, requestID: 1)
  let rotated = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  try scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == gateway {
      switch change {
      case "unbound": document.identities[index].bindings = []
      case "revoked": document.identities[index].status = .revoked
      default: document.identities[index].identityKey.publicKey = rotated
      }
    }
  }
  sessions.sweep()
  #expect(log.closeReasons == ["roster_entry_changed"])
  #expect(ends.all.map(\.reason) == [.rosterChanged])
}

/// A routed session whose responder's entry is unchanged ends once the responder may no longer serve, as its serving
/// binding expired: by the sweep, with no link involved.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionEndsOnceItsResponderNoLongerServes() throws {
  let scene = try routedScene(servingUntil: Fleet.start + 30)
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  try openRouted(sessions, scene, requestID: 1)
  sessions.sweep()
  #expect(log.closeReasons.isEmpty)
  scene.clock.advance(by: 31)
  sessions.sweep()
  #expect(log.closeReasons == ["responder_not_serving"])
  #expect(ends.all.map(\.reason) == [.rosterChanged])
}

/// A pending routed session past its wait ends with no `ended`: the gateway's own wait ends its side. It counts as a
/// hello that never opened.
@Test(.timeLimit(.minutes(1))) func aPendingRoutedSessionPastItsWaitEndsWithNoEnded() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.pendingSeconds = 5
  let sessions = store(scene, settings, log: log, ends: ends)
  let awaiting = try forwarded(sessions, scene, requestID: 1)
  let pending = try forwarded(sessions, scene, requestID: 2)
  #expect(sessions.routedAccepted(pending.sessionID))
  scene.clock.advance(by: 6)
  sessions.sweep()
  #expect(log.closeReasons == ["pending_expired", "pending_expired"])
  #expect(ends.all.map(\.reason) == [nil, nil])
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 2])
  #expect(!sessions.routedAccepted(awaiting.sessionID))
}

/// A reset of the clock ends every routed session, told as `clock_reset`; the coordinator's stop sends no `ended`, as
/// it closes the links.
@Test(.timeLimit(.minutes(1))) func aClockResetEndsRoutedSessionsAndAStopSendsNoEnded() throws {
  let scene = try routedScene()
  let ends = RoutedEnds()
  let sessions = store(scene, log: CapturedLog(), ends: ends)
  try openRouted(sessions, scene, requestID: 1)
  try forwarded(sessions, scene, as: Fleet.agent, requestID: 2)
  sessions.closeAll(.clockReset)
  #expect(Set(ends.all.map(\.requestID)) == [1, 2])
  #expect(ends.all.allSatisfy { $0.reason == .clockReset })
  let stopping = RoutedEnds()
  let stopped = store(scene, log: CapturedLog(), ends: stopping)
  try openRouted(stopped, scene)
  stopped.closeAll(.shutdown)
  #expect(stopping.all.map(\.reason) == [nil])
}

// MARK: Frames

/// A routed session opens when its gateway acknowledges its finish, and counts among the open sessions.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionOpensWithItsAcknowledgedFinish() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let hello = try forwarded(sessions, scene)
  // Nothing of it can be sealed before its accept: its hello's exchange is in flight.
  #expect(throws: RoutedFrameRefusal.inFlight) {
    try sessions.admitRouted(frame(.finish, hello.sessionID, counter: 0), from: .direct)
  }
  #expect(sessions.routedAccepted(hello.sessionID))
  #expect(!sessions.routedAccepted(hello.sessionID))
  let finish = try sessions.admitRouted(frame(.finish, hello.sessionID, counter: 0), from: .direct)
  #expect(finish.sessionID == hello.sessionID && finish.responder == gateway && finish.type == .finish)
  #expect(finish.counter == 0 && finish.responseCounter == 0)
  #expect(sessions.metrics.value(MetricCatalog.sessionsActive) == nil)
  try sessions.settleRouted(finish, opened: true)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "opened"]: 1])
  #expect(sessions.metrics.value(MetricCatalog.sessionsActive) == 1)
  #expect(sessions.metrics.value(MetricCatalog.routedSessionsActive) == 1)
  #expect(log.lines("session_opened").first?["peer"]?.description == Fleet.laptop)
  #expect(
    sessions.metrics.series(MetricCatalog.routedFramesTotal)
      == [["result": "opened"]: 1, ["result": "refused_in_flight"]: 1])
}

/// A frame of no routed session held for its origin is unknown, and one no session could open, by its layout, is
/// malformed.
@Test(.timeLimit(.minutes(1))) func aFrameOfNoRoutedSessionHeldIsRefused() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  #expect(throws: RoutedFrameRefusal.unknown) {
    try sessions.admitRouted(frame(.request, id, counter: 1), from: .relay)
  }
  #expect(throws: RoutedFrameRefusal.unknown) {
    try sessions.admitRouted(frame(.request, SessionID(prefixOf: Data(count: 32)), counter: 1), from: .direct)
  }
  #expect(throws: RoutedFrameRefusal.malformed) { try sessions.admitRouted(Data([0, 1]), from: .direct) }
  #expect(throws: RoutedFrameRefusal.malformed) {
    try sessions.admitRouted(frame(.request, id, counter: 1).dropLast(), from: .direct)
  }
  #expect(
    sessions.metrics.series(MetricCatalog.envelopeRejectsTotal)
      == [["reason": "session_unknown"]: 2, ["reason": "malformed_frame"]: 2])
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal) == [["result": "opened"]: 1])
}

/// A frame must carry the counter its direction has reached, which moves only once the gateway's answer shows a
/// frame opened: one already passed and one ahead are refused, and the frame after one that did not open is taken.
@Test(.timeLimit(.minutes(1))) func aRoutedFrameMustCarryTheCounterItsDirectionReached() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  for counter: UInt32 in [0, 2] {
    #expect(throws: RoutedFrameRefusal.counter) {
      try sessions.admitRouted(frame(.request, id, counter: counter), from: .direct)
    }
  }
  let junk = try sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct)
  #expect(junk.responseCounter == 0)
  try sessions.settleRouted(junk, opened: false)
  let request = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  try sessions.settleRouted(request, opened: true)
  #expect(throws: RoutedFrameRefusal.counter) {
    try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  }
  let next = try sessions.admitRouted(frame(.request, id, counter: 2), from: .direct)
  #expect(next.responseCounter == 1)
  #expect(
    sessions.metrics.series(MetricCatalog.routedFramesTotal)
      == [["result": "opened"]: 2, ["result": "refused_counter"]: 3])
}

/// One exchange is in flight at a time. A frame refused because one is never reached the gateway, so the same bytes
/// sent again once the one in flight settles are forwarded, its counter still the one its direction has reached.
@Test(.timeLimit(.minutes(1))) func aFrameRefusedInFlightIsForwardedWhenSentAgain() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  let junk = try sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct)
  let genuine = frame(.request, id, counter: 1)
  #expect(throws: RoutedFrameRefusal.inFlight) { try sessions.admitRouted(genuine, from: .direct) }
  try sessions.settleRouted(junk, opened: false)
  let resent = try sessions.admitRouted(genuine, from: .direct)
  #expect(resent.counter == 1 && resent.ticket != junk.ticket)
  try sessions.settleRouted(resent, opened: true)
  _ = try sessions.admitRouted(frame(.request, id, counter: 2), from: .direct)
  #expect(
    sessions.metrics.series(MetricCatalog.routedFramesTotal)
      == [["result": "opened"]: 2, ["result": "refused_in_flight"]: 1])
}

/// Each frame out is settled once: a second settle of the frame in flight, or of a close, finds it no longer out,
/// throws as of no session and counts nothing.
@Test(.timeLimit(.minutes(1))) func aRoutedFrameIsSettledOnce() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  let request = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  let close = try sessions.admitRouted(frame(.close, id, counter: 2), from: .direct)
  try sessions.settleRouted(request, opened: false)
  try sessions.settleRouted(close, opened: false)
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(request, opened: true) }
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(close, opened: true) }
  // Neither moved the counter, so the next frame is still at 1.
  _ = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  #expect(sessions.metrics.series(MetricCatalog.envelopeRejectsTotal).isEmpty)
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal) == [["result": "opened"]: 1])
}

/// A session may have two closes out at once, each settled once by its own ticket, and a third is refused as in
/// flight, to be sent again once one settles. A close sent again with the same bytes is forwarded again, and the copy
/// still out when the first ends the session comes back with its end.
@Test(.timeLimit(.minutes(1))) func twoClosesMayBeOutAtOnceEachSettledOnce() throws {
  let scene = try routedScene()
  let ends = RoutedEnds()
  let sessions = store(scene, log: CapturedLog(), ends: ends)
  let id = try openRouted(sessions, scene)
  let request = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  let closing = frame(.close, id, counter: 2)
  let first = try sessions.admitRouted(closing, from: .direct)
  let second = try sessions.admitRouted(closing, from: .direct)
  #expect(throws: RoutedFrameRefusal.inFlight) { try sessions.admitRouted(closing, from: .direct) }
  try sessions.settleRouted(second, opened: false)
  let third = try sessions.admitRouted(closing, from: .direct)
  #expect(Set([first.ticket, second.ticket, third.ticket]).count == 3)
  try sessions.settleRouted(first, opened: true)
  #expect(
    ends.all == [
      RoutedEnd(
        sessionID: id, responder: gateway, requestID: 7, reason: nil, tickets: [request.ticket, third.ticket])
    ])
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(third, opened: true) }
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(second, opened: false) }
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal)[["result": "refused_in_flight"]] == 1)
}

/// At most `routed_frames_per_second` frames of a session are forwarded in a second, closes and frames that did not
/// open counted among them. A frame refused over the rate never reached the gateway, so it is forwarded when sent
/// again in a later second.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionIsForwardedNoFasterThanItsRate() throws {
  let scene = try routedScene()
  let elapsed = Elapsed()
  var link = LinkSettings()
  link.routedFramesPerSecond = 4
  let sessions = store(scene, link: link, log: CapturedLog(), elapsed: elapsed)
  let id = try openRouted(sessions, scene)
  elapsed.advance(by: .seconds(1))
  try sessions.settleRouted(
    try sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct), opened: false)
  try sessions.settleRouted(
    try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct), opened: true)
  try sessions.settleRouted(
    try sessions.admitRouted(frame(.close, id, counter: 2), from: .direct), opened: false)
  _ = try sessions.admitRouted(frame(.request, id, counter: 2), from: .direct)
  let close = frame(.close, id, counter: 3)
  #expect(throws: RoutedFrameRefusal.rate) { try sessions.admitRouted(close, from: .direct) }
  elapsed.advance(by: .milliseconds(999))
  #expect(throws: RoutedFrameRefusal.rate) { try sessions.admitRouted(close, from: .direct) }
  elapsed.advance(by: .milliseconds(1))
  _ = try sessions.admitRouted(close, from: .direct)
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal)[["result": "refused_rate"]] == 2)
}

/// A close is forwarded while a frame is in flight, at the counter after it, and ends the session once acknowledged.
/// The gateway, having ended it, is sent no `ended`, but the frame still out comes back with the end, and a settle of
/// it finds no session and counts nothing.
@Test(.timeLimit(.minutes(1))) func aCloseIsForwardedWhileAFrameIsInFlight() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  let id = try openRouted(sessions, scene)
  let request = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  #expect(throws: RoutedFrameRefusal.inFlight) {
    try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  }
  #expect(throws: RoutedFrameRefusal.counter) {
    try sessions.admitRouted(frame(.close, id, counter: 3), from: .direct)
  }
  let close = try sessions.admitRouted(frame(.close, id, counter: 2), from: .direct)
  try sessions.settleRouted(close, opened: true)
  #expect(log.closeReasons == ["peer_closed"])
  #expect(
    ends.all == [
      RoutedEnd(sessionID: id, responder: gateway, requestID: 7, reason: nil, tickets: [request.ticket])
    ])
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(request, opened: true) }
  #expect(sessions.metrics.series(MetricCatalog.envelopeRejectsTotal).isEmpty)
  #expect(sessions.metrics.value(MetricCatalog.routedSessionsActive) == 0)
}

/// More refused frames of one routed session than the threshold within the window raise `routed_frames_refused`
/// once per window, naming the session's initiator.
@Test(.timeLimit(.minutes(1))) func refusedRoutedFramesPastTheThresholdRaiseOncePerWindow() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  var link = LinkSettings()
  link.routedFramesRefusedAlertThreshold = 10
  link.routedFramesRefusedAlertWindowSeconds = 60
  let sessions = store(scene, link: link, log: log)
  let id = try openRouted(sessions, scene)
  func refuse() {
    #expect(throws: RoutedFrameRefusal.counter) {
      try sessions.admitRouted(frame(.request, id, counter: 9), from: .direct)
    }
  }
  for _ in 0..<10 { refuse() }
  #expect(alerts(log, "routed_frames_refused").isEmpty)
  refuse()
  let raised = try #require(alerts(log, "routed_frames_refused").first)
  #expect(raised["session_id"]?.description == id.description)
  #expect(raised["peer"]?.description == Fleet.laptop)
  #expect(raised["threshold"]?.description == "10")
  #expect(raised["window_seconds"]?.description == "60")
  for _ in 0..<20 { refuse() }
  #expect(alerts(log, "routed_frames_refused").count == 1)
  scene.clock.advance(by: 60)
  for _ in 0..<11 { refuse() }
  #expect(alerts(log, "routed_frames_refused").count == 2)
  #expect(sessions.metrics.series(MetricCatalog.alertsTotal) == [["alert": "routed_frames_refused"]: 2])
}

/// How the coordinator ends a routed session with frames out.
enum EndingWithFramesOut: CaseIterable {
  case sweep
  case eviction
  case clockReset
  case pendingExpiry
  case shutdown
}

/// Whatever ends a routed session, the frames it had out, the one in flight and the closes, come back with its end,
/// so each waiter is answered at once; an `ended` is sent only for an end the link names. A settle of one of them
/// then finds no session.
@Test(.timeLimit(.minutes(1)), arguments: EndingWithFramesOut.allCases)
func aRoutedSessionsFramesOutComeBackWithItsEnd(ending: EndingWithFramesOut) throws {
  let scene = try routedScene()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.perIdentity = 1
  settings.pendingSeconds = 5
  settings.maximumAgeSeconds = 300
  let sessions = store(scene, settings, log: CapturedLog(), ends: ends)
  let id: SessionID
  let out: [AdmittedRoutedFrame]
  if ending == .pendingExpiry {
    id = try forwarded(sessions, scene).sessionID
    #expect(sessions.routedAccepted(id))
    out = [try sessions.admitRouted(frame(.finish, id, counter: 0), from: .direct)]
  } else {
    id = try openRouted(sessions, scene)
    out = [
      try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct),
      try sessions.admitRouted(frame(.close, id, counter: 2), from: .direct),
    ]
  }
  let reason: LinkEndReason?
  switch ending {
  case .sweep:
    scene.clock.advance(by: 301)
    sessions.sweep()
    reason = .aged
  case .eviction:
    try forwarded(sessions, scene, requestID: 8)
    reason = .evicted
  case .clockReset:
    sessions.closeAll(.clockReset)
    reason = .clockReset
  case .pendingExpiry:
    scene.clock.advance(by: 6)
    sessions.sweep()
    reason = nil
  case .shutdown:
    sessions.closeAll(.shutdown)
    reason = nil
  }
  #expect(
    ends.all == [
      RoutedEnd(sessionID: id, responder: gateway, requestID: 7, reason: reason, tickets: out.map(\.ticket))
    ])
  for frame in out {
    #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(frame, opened: false) }
  }
}

/// A routed session that has to end as a frame arrives is ended first, and the frame finds no session.
@Test(.timeLimit(.minutes(1))) func aFrameOfARoutedSessionPastItsIdleLimitEndsIt() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  let sessions = store(scene, settings, log: log, ends: ends)
  let id = try openRouted(sessions, scene)
  scene.clock.advance(by: 61)
  #expect(throws: RoutedFrameRefusal.unknown) {
    try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  }
  #expect(log.closeReasons == ["idle"])
  #expect(ends.all.map(\.reason) == [.idle])
}

// MARK: Forwarding

/// A routed hello to a gateway that holds no link is refused `responder_unavailable` once it is recorded and charged,
/// as one to a gateway that does not serve is, logged every time, and ends no session of its initiator's to make room.
@Test(.timeLimit(.minutes(1))) func aHelloToAGatewayWithNoLinkIsRefusedOnceRecordedAndEndsNothing() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 2
  var budget = RateLimitSettings()
  budget.handshakesPerMinute = 3
  let linked = Mutex(true)
  let sessions = store(scene, settings, log: log, rateLimits: budget, linked: { _ in linked.withLock { $0 } })
  try forwarded(sessions, scene, requestID: 1)
  try forwarded(sessions, scene, requestID: 2)
  linked.withLock { $0 = false }
  let hello = try routedInitiator(scene).hello
  #expect(throws: SessionRefusal.responderUnavailable) {
    try sessions.openRouted(hello, as: SessionScene.coordinatorID, from: .direct)
  }
  #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
    try sessions.openRouted(hello, as: SessionScene.coordinatorID, from: .direct)
  }
  #expect(log.closeReasons.isEmpty)
  let refusals = log.lines("session_refused").filter { $0["reason"]?.description == "responder_unavailable" }
  #expect(refusals.map { $0["peer"]?.description } == [Fleet.laptop])
  #expect(
    sessions.metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "responder_unavailable"]) == 1)
  #expect(sessions.metrics.value(MetricCatalog.handshakesTotal, ["result": "refused"]) == 2)
  // Charged: the budget of three is spent.
  linked.withLock { $0 = true }
  #expect(throws: SessionRefusal.rateLimited(retryAfterSeconds: 20)) {
    try sessions.openRouted(try routedInitiator(scene).hello, as: SessionScene.coordinatorID, from: .direct)
  }
}

/// A roster adopted while a routed hello was checked is the one it is held under: a hello that roster would end at
/// once is refused and holds nothing. Signed under an epoch the roster has left, it is `stale_epoch`, so its initiator
/// catches up; with its initiator's or responder's entry changed, `responder_unavailable`, to be sent again as a new
/// hello. The session its initiator held before ends for the change, never to make room.
@Test(.timeLimit(.minutes(1)), arguments: ["epoch", "responder entry", "initiator entry"])
func aHelloTheRosterHeldAsItIsHeldWouldEndIsRefused(change: String) throws {
  let scene = try routedScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 1
  let reads = Mutex(0)
  let roster = scene.roster
  let sessions = store(
    scene, settings, log: log,
    roster: {
      // The second read of each hello is the one it is held under.
      let read = reads.withLock {
        $0 += 1
        return $0
      }
      if read == 4 {
        do {
          try scene.adopt { document in
            switch change {
            case "epoch": document.epoch += 1
            default:
              let id = change == "responder entry" ? gateway : Fleet.laptop
              for index in document.identities.indices where document.identities[index].id == id {
                document.identities[index].labels.append("moved")
              }
            }
          }
        } catch {
          Issue.record(error)
        }
      }
      return roster.current
    })
  let held = try forwarded(sessions, scene, requestID: 1)
  let hello = try routedInitiator(scene).hello
  let expected: SessionRefusal =
    change == "epoch" ? .handshake(.object(.staleEpoch)) : .responderUnavailable
  #expect(throws: expected) {
    try sessions.openRouted(hello, as: SessionScene.coordinatorID, from: .direct)
  }
  #expect(log.closeReasons == [change == "epoch" ? "epoch_changed" : "roster_entry_changed"])
  #expect(!sessions.routedHelloForwarded(held.sessionID, requestID: 1))
  #expect(
    !sessions.routedHelloForwarded(Transcript.sessionID(of: try SignedObject(parsing: hello)), requestID: 2))
  #expect(
    sessions.metrics.series(MetricCatalog.handshakesTotal) == [
      ["result": "refused"]: 1, ["result": "unfinished"]: 1,
    ])
  #expect(log.lines("session_refused").last?["reason"]?.description == expected.reason)
}

extension SessionRefusal {
  /// The reason a test expects this refusal logged with.
  fileprivate var reason: String {
    switch self {
    case .handshake(let rejection): rejection.reason
    default: "responder_unavailable"
    }
  }
}

/// A hello its gateway refused, or whose answer never came, is let go awaiting its accept, counted refused once and
/// logged with its reason, and its gateway is told nothing. A session accepted meanwhile is not let go.
@Test(.timeLimit(.minutes(1))) func aHelloItsGatewayRefusedIsLetGoAndCountedOnce() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  let refused = try forwarded(sessions, scene, requestID: 1).sessionID
  sessions.routedHelloRefused(refused, reason: "verification_busy", checkedHere: false)
  sessions.routedHelloRefused(refused, reason: "verification_busy", checkedHere: false)
  #expect(!sessions.routedAccepted(refused))
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "refused"]: 1])
  #expect(sessions.metrics.series(MetricCatalog.envelopeRejectsTotal).isEmpty)
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["verification_busy"])
  #expect(log.lines("session_refused").first?["peer"]?.description == Fleet.laptop)
  let unanswered = try forwarded(sessions, scene, requestID: 2).sessionID
  sessions.routedHelloRefused(unanswered, reason: "responder_unavailable", checkedHere: true)
  #expect(
    sessions.metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "responder_unavailable"]) == 1)
  let accepted = try openRouted(sessions, scene, requestID: 3)
  sessions.routedHelloRefused(accepted, reason: "verification_busy", checkedHere: false)
  try sessions.settleRouted(
    try sessions.admitRouted(frame(.request, accepted, counter: 1), from: .direct), opened: false)
  #expect(ends.all.isEmpty)
  #expect(log.closeReasons.isEmpty)
}

/// A gateway's `ended` ends its own session alone, whatever its reason, a token no one knows included: the waiters on
/// the session's frames out are answered at once, and the gateway is told nothing back. Another gateway's `ended` for
/// it, or one for no session held, ends nothing.
@Test(.timeLimit(.minutes(1))) func aGatewaysEndedEndsOnlyItsOwnSessionAndTellsItNothing() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  let id = try openRouted(sessions, scene, requestID: 4)
  let request = try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  let close = try sessions.admitRouted(frame(.close, id, counter: 2), from: .direct)
  #expect(!sessions.responderEnded(id, by: Fleet.mac, reason: "idle"))
  let other = try #require(SessionID(bytes: Data(repeating: 7, count: SessionID.count)))
  #expect(!sessions.responderEnded(other, by: gateway, reason: "idle"))
  #expect(sessions.isOut(request))
  #expect(sessions.responderEnded(id, by: gateway, reason: "a_reason_no_one_knows"))
  #expect(
    ends.all == [
      RoutedEnd(
        sessionID: id, responder: gateway, requestID: 4, reason: nil, tickets: [request.ticket, close.ticket])
    ])
  let closed = try #require(log.lines("session_closed").first)
  #expect(closed["reason"]?.description == "responder_ended")
  #expect(closed["responder_reason"]?.description == "a_reason_no_one_knows")
  #expect(!sessions.isOut(request))
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(request, opened: true) }
  #expect(sessions.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  #expect(!sessions.responderEnded(id, by: gateway, reason: "idle"))
}

/// A frame of a routed session is told from one of the coordinator's own by its header, for the origin its session
/// opened on alone, and screened as one: what a transport reads before the rest.
@Test(.timeLimit(.minutes(1))) func aRoutedFrameIsToldByItsHeaderAndScreened() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let id = try openRouted(sessions, scene)
  let request = frame(.request, id, counter: 1)
  #expect(sessions.routes(request, from: .direct))
  #expect(!sessions.routes(request, from: .relay))
  #expect(!sessions.routes(Data("not a frame".utf8), from: .direct))
  try sessions.screen(request.prefix(Frame.headerCount), from: .direct)
  #expect(throws: SessionRefusal.unknown) {
    try sessions.screen(request.prefix(Frame.headerCount), from: .relay)
  }
  let handshake = try scene.initiator()
  let (own, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  _ = try sessions.receive(finish, from: .direct)
  #expect(!sessions.routes(try own.seal(SessionRequest(method: "GET", path: "/")), from: .direct))
  let admitted = try sessions.admitRouted(request, from: .direct)
  #expect(sessions.isOut(admitted))
  try sessions.settleRouted(admitted, opened: false)
  #expect(!sessions.isOut(admitted))
}

/// A routed finish is charged one unit of its initiator's handshake budget once it is to be forwarded, as its hello
/// was. Over the budget it is refused with the budget's wait and never forwarded: its pending session is let go with
/// no `session_closed` and no `ended`, its hello counted refused and no envelope rejected, and a close it had out is
/// answered at once.
@Test(.timeLimit(.minutes(1))) func aRoutedFinishOverItsInitiatorsBudgetLetsItsPendingSessionGo() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  var budget = RateLimitSettings()
  budget.handshakesPerMinute = 3
  let sessions = store(scene, log: log, ends: ends, rateLimits: budget)
  // A hello and its finish spend two of the three.
  try openRouted(sessions, scene, requestID: 1)
  let pending = try forwarded(sessions, scene, requestID: 2).sessionID
  #expect(sessions.routedAccepted(pending))
  let close = try sessions.admitRouted(frame(.close, pending, counter: 0), from: .direct)
  #expect {
    try sessions.admitRouted(frame(.finish, pending, counter: 0), from: .direct)
  } throws: { error in
    guard case .overBudget(let seconds) = error as? RoutedFrameRefusal else { return false }
    return seconds > 0
  }
  #expect(sessions.metrics.series(MetricCatalog.envelopeRejectsTotal).isEmpty)
  #expect(
    ends.all == [
      RoutedEnd(sessionID: pending, responder: gateway, requestID: 2, reason: nil, tickets: [close.ticket])
    ])
  #expect(throws: RoutedFrameRefusal.unknown) {
    try sessions.admitRouted(frame(.finish, pending, counter: 0), from: .direct)
  }
  #expect(
    sessions.metrics.series(MetricCatalog.envelopeRejectsTotal) == [["reason": "session_unknown"]: 1])
  #expect(log.closeReasons.isEmpty)
  #expect(sessions.metrics.value(MetricCatalog.handshakesTotal, ["result": "refused"]) == 1)
  #expect(sessions.metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "handshake"]) == 1)
  #expect(log.lines("rate_limited").first?["peer"]?.description == Fleet.laptop)
  // Only the first session's finish: the refused one counted toward no result.
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal) == [["result": "opened"]: 1])
}

/// A routed finish refused over the rate is not charged, so sent again in a later second it is charged once: a budget
/// with room for its hello and one finish still forwards it.
@Test(.timeLimit(.minutes(1))) func aRoutedFinishRefusedOverTheRateIsNotCharged() throws {
  let scene = try routedScene()
  let elapsed = Elapsed()
  var link = LinkSettings()
  link.routedFramesPerSecond = 1
  var budget = RateLimitSettings()
  budget.handshakesPerMinute = 2
  let sessions = store(scene, link: link, log: CapturedLog(), elapsed: elapsed, rateLimits: budget)
  let pending = try forwarded(sessions, scene).sessionID
  #expect(sessions.routedAccepted(pending))
  _ = try sessions.admitRouted(frame(.close, pending, counter: 0), from: .direct)
  let finish = frame(.finish, pending, counter: 0)
  #expect(throws: RoutedFrameRefusal.rate) { try sessions.admitRouted(finish, from: .direct) }
  elapsed.advance(by: .seconds(1))
  #expect(try sessions.admitRouted(finish, from: .direct).type == .finish)
  #expect(sessions.metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "handshake"]) == nil)
}

/// Every session ending at once leaves the tickets counting on, so a frame taken after never shares a ticket, and so a
/// waiter, with one taken before.
@Test(.timeLimit(.minutes(1))) func routedTicketsKeepCountingAcrossEveryEnd() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let before = try sessions.admitRouted(
    frame(.request, try openRouted(sessions, scene, requestID: 1), counter: 1), from: .direct)
  sessions.closeAll(.clockReset)
  let after = try sessions.admitRouted(
    frame(.request, try openRouted(sessions, scene, requestID: 2), counter: 1), from: .direct)
  #expect(after.ticket > before.ticket)
}
