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
private func routedScene(serveMark: Bool = false) throws -> SessionScene {
  let scene = try SessionScene()
  try scene.adopt { document in
    document.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
    for index in document.identities.indices where document.identities[index].id == gateway {
      document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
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
  rateLimits: RateLimitSettings? = nil
) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  return SessionStore(
    settings: settings, clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: replayStore, metrics: instruments.metrics, alerts: instruments.alerts, logger: logger,
    linkSettings: link,
    rateLimits: rateLimits.map {
      RateLimits(
        settings: $0, elapsed: { elapsed.reading }, metrics: instruments.metrics, alerts: instruments.alerts,
        logger: logger)
    },
    elapsed: { elapsed.reading }, routedEnded: ends.record)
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
  let finish = try #require(
    store.admitRouted(frame(.finish, hello.sessionID, counter: 0), from: .direct).forwarded)
  _ = try store.settleRouted(finish, opened: true)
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
      RoutedEnd(sessionID: routed.sessionID, responder: gateway, requestID: 41, reason: .evicted, frames: [])
    ])

  // A routed hello at the limit ends the identity's oldest pending session, the coordinator's own.
  _ = try forwarded(sessions, scene, requestID: 42)
  #expect(log.closeReasons == ["evicted", "evicted"])
  #expect(ends.all.count == 1)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 2])
}

/// A routed session whose hello was never forwarded has nothing to tell its gateway when it ends.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionNeverForwardedEndsUntold() throws {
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
  #expect(ends.all.isEmpty)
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
  #expect(ends.all == [RoutedEnd(sessionID: id, responder: gateway, requestID: 7, reason: .idle, frames: [])])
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

/// A pending routed session past its wait ends untold: the gateway's own wait ends its side. It counts as a hello
/// that never opened.
@Test(.timeLimit(.minutes(1))) func aPendingRoutedSessionPastItsWaitEndsUntold() throws {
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
  #expect(ends.all.isEmpty)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 2])
  #expect(!sessions.routedAccepted(awaiting.sessionID))
}

/// A reset of the clock ends every routed session, told as `clock_reset`; the coordinator's stop tells nothing, as
/// it closes the links.
@Test(.timeLimit(.minutes(1))) func aClockResetEndsRoutedSessionsAndAStopTellsNothing() throws {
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
  #expect(stopping.all.isEmpty)
}

// MARK: Frames

extension RoutedAdmission {
  /// The frame, when it is to be forwarded at once.
  fileprivate var forwarded: AdmittedRoutedFrame? {
    guard case .forward(let frame) = self else { return nil }
    return frame
  }

  /// The frame, when it waits behind the one in flight.
  fileprivate var queued: AdmittedRoutedFrame? {
    guard case .queued(let frame) = self else { return nil }
    return frame
  }
}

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
  let sent = frame(.finish, hello.sessionID, counter: 0)
  let finish = try #require(sessions.admitRouted(sent, from: .direct).forwarded)
  #expect(finish.sessionID == hello.sessionID && finish.responder == gateway && finish.type == .finish)
  #expect(finish.counter == 0 && finish.responseCounter == 0 && finish.frame == sent)
  #expect(sessions.metrics.value(MetricCatalog.sessionsActive) == nil)
  #expect(try sessions.settleRouted(finish, opened: true) == RoutedSettlement(next: nil, refused: []))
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
  let junk = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).forwarded)
  #expect(junk.responseCounter == 0)
  #expect(try sessions.settleRouted(junk, opened: false) == RoutedSettlement(next: nil, refused: []))
  let request = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).forwarded)
  _ = try sessions.settleRouted(request, opened: true)
  #expect(throws: RoutedFrameRefusal.counter) {
    try sessions.admitRouted(frame(.request, id, counter: 1), from: .direct)
  }
  let next = try #require(sessions.admitRouted(frame(.request, id, counter: 2), from: .direct).forwarded)
  #expect(next.responseCounter == 1)
  #expect(
    sessions.metrics.series(MetricCatalog.routedFramesTotal)
      == [["result": "opened"]: 2, ["result": "refused_counter"]: 3])
}

/// A junk frame with the right counter, which anyone who sees the session id can send, holds no place: the genuine
/// frame sent while it is in flight waits behind it, and is forwarded as the junk is refused.
@Test(.timeLimit(.minutes(1))) func aJunkFrameAheadOfTheGenuineOneHoldsNoPlace() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  let junk = try #require(
    sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct).forwarded)
  let sent = frame(.request, id, counter: 1)
  let genuine = try #require(sessions.admitRouted(sent, from: .direct).queued)
  #expect(genuine.frame == sent && genuine.ticket != junk.ticket)
  #expect(try sessions.settleRouted(junk, opened: false) == RoutedSettlement(next: genuine, refused: []))
  #expect(try sessions.settleRouted(genuine, opened: true) == RoutedSettlement(next: nil, refused: []))
  _ = try #require(sessions.admitRouted(frame(.request, id, counter: 2), from: .direct).forwarded)
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal) == [["result": "opened"]: 2])
}

/// A frame waiting behind one that then opened carries a counter its direction has passed, and is refused so, to be
/// answered as a frame refused at once would be.
@Test(.timeLimit(.minutes(1))) func aFrameQueuedBehindOneThatOpenedIsRefusedItsCounter() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  let genuine = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).forwarded)
  let junk = try #require(
    sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct).queued)
  #expect(
    try sessions.settleRouted(genuine, opened: true)
      == RoutedSettlement(next: nil, refused: [RefusedRoutedFrame(frame: junk, refusal: .counter)]))
  _ = try #require(sessions.admitRouted(frame(.request, id, counter: 2), from: .direct).forwarded)
  #expect(
    sessions.metrics.series(MetricCatalog.routedFramesTotal)
      == [["result": "opened"]: 2, ["result": "refused_counter"]: 1])
}

/// The frames waiting behind the one in flight hold at most `routed_session_bytes_in_flight` between them; past it a
/// frame is refused as in flight. A `close` is never held to it, so a device can always end its session.
@Test(.timeLimit(.minutes(1))) func theFramesWaitingAreBoundedByRoutedSessionBytesInFlight() throws {
  let scene = try routedScene()
  let sessions = store(scene, log: CapturedLog())
  let id = try openRouted(sessions, scene)
  // Two of these fit in the default bound, one frame's largest message, and a third does not.
  let half = frame(.request, id, counter: 1, buckets: 2_048)
  #expect(2 * half.count <= LinkMessage.maximumCount && 3 * half.count > LinkMessage.maximumCount)
  let junk = try #require(sessions.admitRouted(half, from: .direct).forwarded)
  let first = try #require(sessions.admitRouted(half, from: .direct).queued)
  _ = try #require(sessions.admitRouted(half, from: .direct).queued)
  #expect(throws: RoutedFrameRefusal.inFlight) { try sessions.admitRouted(half, from: .direct) }
  _ = try #require(sessions.admitRouted(frame(.close, id, counter: 2), from: .direct).forwarded)
  // Forwarding a waiting frame makes room for another.
  #expect(try sessions.settleRouted(junk, opened: false) == RoutedSettlement(next: first, refused: []))
  _ = try #require(sessions.admitRouted(half, from: .direct).queued)
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal)[["result": "refused_in_flight"]] == 1)
}

/// A frame that does not open gives back its place in `routed_frames_per_second`, so junk sent as fast as the rate
/// allows starves no genuine frame of it.
@Test(.timeLimit(.minutes(1))) func junkAtTheRateStarvesNoGenuineFrame() throws {
  let scene = try routedScene()
  let elapsed = Elapsed()
  let sessions = store(scene, log: CapturedLog(), elapsed: elapsed)
  let id = try openRouted(sessions, scene)
  elapsed.advance(by: .seconds(1))
  for _ in 0..<LinkSettings().routedFramesPerSecond {
    let junk = try #require(
      sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct).forwarded)
    _ = try sessions.settleRouted(junk, opened: false)
  }
  let genuine = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).forwarded)
  _ = try sessions.settleRouted(genuine, opened: true)
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal) == [["result": "opened"]: 2])
}

/// At most `routed_frames_per_second` frames of a session are forwarded in a second that open or have yet to settle,
/// closes counted among them.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionIsForwardedNoFasterThanItsRate() throws {
  let scene = try routedScene()
  let elapsed = Elapsed()
  var link = LinkSettings()
  link.routedFramesPerSecond = 4
  let sessions = store(scene, link: link, log: CapturedLog(), elapsed: elapsed)
  let id = try openRouted(sessions, scene)
  elapsed.advance(by: .seconds(1))
  for counter: UInt32 in 1...3 {
    let request = try #require(
      sessions.admitRouted(frame(.request, id, counter: counter), from: .direct).forwarded)
    _ = try sessions.settleRouted(request, opened: true)
  }
  let close = try #require(sessions.admitRouted(frame(.close, id, counter: 4), from: .direct).forwarded)
  #expect(throws: RoutedFrameRefusal.rate) {
    try sessions.admitRouted(frame(.request, id, counter: 4), from: .direct)
  }
  #expect(throws: RoutedFrameRefusal.rate) {
    try sessions.admitRouted(frame(.close, id, counter: 4), from: .direct)
  }
  // The close did not open, and gives its place back.
  _ = try sessions.settleRouted(close, opened: false)
  let request = try #require(sessions.admitRouted(frame(.request, id, counter: 4), from: .direct).forwarded)
  _ = try sessions.settleRouted(request, opened: true)
  #expect(throws: RoutedFrameRefusal.rate) {
    try sessions.admitRouted(frame(.request, id, counter: 5), from: .direct)
  }
  elapsed.advance(by: .milliseconds(999))
  #expect(throws: RoutedFrameRefusal.rate) {
    try sessions.admitRouted(frame(.request, id, counter: 5), from: .direct)
  }
  elapsed.advance(by: .milliseconds(1))
  _ = try #require(sessions.admitRouted(frame(.request, id, counter: 5), from: .direct).forwarded)
  #expect(sessions.metrics.series(MetricCatalog.routedFramesTotal)[["result": "refused_rate"]] == 4)
}

/// A close is forwarded while a frame is in flight, at the counter after it, and ends the session once acknowledged,
/// which the gateway, having ended it, is not told; the frames waiting are then of no session, and a settle of the
/// frame in flight finds none and counts nothing.
@Test(.timeLimit(.minutes(1))) func aCloseIsForwardedWhileAFrameIsInFlight() throws {
  let scene = try routedScene()
  let log = CapturedLog()
  let ends = RoutedEnds()
  let sessions = store(scene, log: log, ends: ends)
  let id = try openRouted(sessions, scene)
  let request = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).forwarded)
  let waiting = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).queued)
  #expect(throws: RoutedFrameRefusal.counter) {
    try sessions.admitRouted(frame(.close, id, counter: 3), from: .direct)
  }
  let close = try #require(sessions.admitRouted(frame(.close, id, counter: 2), from: .direct).forwarded)
  #expect(
    try sessions.settleRouted(close, opened: true)
      == RoutedSettlement(next: nil, refused: [RefusedRoutedFrame(frame: waiting, refusal: .unknown)]))
  #expect(log.closeReasons == ["peer_closed"])
  #expect(ends.all.isEmpty)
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

/// How the coordinator ends a routed session that has frames unanswered.
enum UnansweredEnding: CaseIterable {
  case sweep
  case eviction
  case clockReset
}

/// The frames a routed session had in flight and waiting when the coordinator ended it come back with its end, so each
/// is answered at once; a settle of one then finds no session.
@Test(.timeLimit(.minutes(1)), arguments: UnansweredEnding.allCases)
func aRoutedSessionsUnansweredFramesComeBackWithItsEnd(ending: UnansweredEnding) throws {
  let scene = try routedScene()
  let ends = RoutedEnds()
  var settings = SessionSettings()
  settings.perIdentity = 1
  settings.maximumAgeSeconds = 300
  let sessions = store(scene, settings, log: CapturedLog(), ends: ends)
  let id = try openRouted(sessions, scene)
  let inFlight = try #require(sessions.admitRouted(frame(.request, id, counter: 1), from: .direct).forwarded)
  let waiting = try #require(
    sessions.admitRouted(frame(.request, id, counter: 1, fill: 0x00), from: .direct).queued)
  let reason: LinkEndReason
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
  }
  #expect(
    ends.all == [
      RoutedEnd(sessionID: id, responder: gateway, requestID: 7, reason: reason, frames: [inFlight, waiting])
    ])
  #expect(throws: RoutedFrameRefusal.unknown) { try sessions.settleRouted(inFlight, opened: false) }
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
