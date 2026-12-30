import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSession
@testable import CerebryteSessionServer

// The coordinator's sessions (docs/spec/session.md, "Ending"; docs/operations.md, "Sessions"): limits, and every way
// a session ends, each logged with its reason.

private func store(
  _ scene: SessionScene, _ settings: SessionSettings = SessionSettings(), log: CapturedLog,
  replayStore: any ReplayStore = InMemoryReplayStore(),
  interleaving: SessionStore.Interleaving = SessionStore.Interleaving(),
  elapsed: (@Sendable () -> Duration)? = nil
) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  return SessionStore(
    settings: settings, clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: replayStore,
    metrics: instruments.metrics, alerts: instruments.alerts, logger: logger,
    frameFreshness: JobObjects.heartbeatFreshness, elapsed: elapsed,
    interleaving: interleaving)
}

/// A whole handshake by `id` through `store`: the client's open session.
private func openSession(
  _ store: SessionStore, _ scene: SessionScene, as id: String = Fleet.laptop
) throws -> InitiatorSession {
  let handshake = try scene.initiator(as: id)
  let (session, finish) = try handshake.accept(
    try store.open(handshake.hello, as: scene.identity, from: .direct))
  guard case .opened = try store.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  return session
}

/// One exchange of a read, answered `status` by the store: what the client opened.
private func exchange(_ store: SessionStore, _ session: InitiatorSession) throws -> InitiatorEvent {
  switch try store.receive(try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct) {
  case .request(let request, let exchange):
    #expect(request == SessionRequest(method: "GET", path: "/jobs"))
    let answer = try store.respond(
      SessionResponse(status: 200), to: exchange, fallback: SessionResponse(status: 500))
    return try session.open(answer)
  case .ending(let close):
    return try session.open(close)
  case .opened, .closed:
    throw SessionSceneError.unexpected("no answer")
  }
}

@Test(.timeLimit(.minutes(1))) func aSessionOpensCarriesRequestsAndCloses() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  for _ in 0..<3 { #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200))) }
  let opened = try #require(log.lines("session_opened").first)
  #expect(opened["session_id"]?.description == session.sessionID.description)
  #expect(opened["peer"]?.description == Fleet.laptop)
  #expect(opened["kind"]?.description == "operator-device")
  #expect(opened["roster_version"]?.description == "2")
  #expect(opened["handshake_ms"] != nil)

  guard case .closed = try sessions.receive(try #require(session.close()), from: .direct) else {
    throw SessionSceneError.unexpected("not closed")
  }
  let closed = try #require(log.lines("session_closed").first)
  #expect(closed["reason"]?.description == "peer_closed")
  #expect(closed["frames_in"]?.description == "5")
  #expect(closed["frames_out"]?.description == "3")
  #expect(closed["age_seconds"]?.description == "0")
}

/// A hello is taken once: a copy is refused under the verifier's reason, whatever store sees it, as a restarted
/// coordinator would with its replay records.
@Test(.timeLimit(.minutes(1))) func aReplayedHelloIsRefused() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let replay = InMemoryReplayStore()
  let handshake = try scene.initiator()
  _ = try store(scene, log: log, replayStore: replay).open(handshake.hello, as: scene.identity, from: .direct)
  for sessions in [store(scene, log: log, replayStore: replay), store(scene, log: log, replayStore: replay)] {
    #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
      try sessions.open(handshake.hello, as: scene.identity, from: .direct)
    }
  }
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["replayed", "replayed"])
}

@Test(.timeLimit(.minutes(1))) func aHelloForAnotherResponderIsRefused() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let handshake = try scene.initiator()
  let other = SessionIdentity(id: Fleet.mac, key: scene.fleet.key(Fleet.mac))
  #expect(throws: SessionRefusal.handshake(.responderMismatch)) {
    try store(scene, log: log).open(handshake.hello, as: other, from: .direct)
  }
  #expect(log.lines("session_refused").first?["reason"]?.description == "responder_mismatch")
  #expect(log.lines("session_refused").first?["peer"]?.description == Fleet.laptop)
}

@Test(.timeLimit(.minutes(1))) func withoutARosterNoSessionOpens() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  let sessions = SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { nil },
    replayStore: InMemoryReplayStore(),
    metrics: instruments.metrics, alerts: instruments.alerts, logger: logger,
    frameFreshness: JobObjects.heartbeatFreshness)
  #expect(throws: SessionRefusal.rosterUnavailable) {
    try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  }
}

/// A finish that does not verify is refused, under the peer, and its pending session is gone.
@Test(.timeLimit(.minutes(1))) func aRefusedFinishEndsItsPendingSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let handshake = try scene.initiator()
  let (_, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  var altered = finish
  altered[altered.count - 1] ^= 1
  #expect(throws: SessionRefusal.handshake(.frame(.unsealFailed))) {
    try sessions.receive(altered, from: .direct)
  }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(finish, from: .direct) }
  let refused = try #require(log.lines("session_refused").first)
  #expect(refused["reason"]?.description == "frame_unseal_failed")
  #expect(refused["peer"]?.description == Fleet.laptop)
}

@Test(.timeLimit(.minutes(1))) func framesOfNoSessionHeldAreUnknownAndMalformedOnesRefused() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let other = store(scene, log: log)
  let session = try openSession(other, scene)
  let frame = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  #expect(throws: SessionRefusal.unknown) { try store(scene, log: log).receive(frame, from: .direct) }
  #expect(throws: SessionRefusal.frame(.malformed)) { try other.receive(Data([0, 1]), from: .direct) }
}

// MARK: Lifetimes

/// A pending session waits for its finish as long as the setting says, through that second, and no longer.
@Test(.timeLimit(.minutes(1))) func aPendingSessionWaitsForItsFinishThroughItsLimit() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let onTime = try scene.initiator()
  let late = try scene.initiator()
  let (_, onTimeFinish) = try onTime.accept(
    try sessions.open(onTime.hello, as: scene.identity, from: .direct))
  let (_, lateFinish) = try late.accept(try sessions.open(late.hello, as: scene.identity, from: .direct))
  scene.clock.advance(by: 30)
  guard case .opened = try sessions.receive(onTimeFinish, from: .direct) else {
    throw SessionSceneError.unexpected("")
  }
  scene.clock.advance(by: 1)
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(lateFinish, from: .direct) }
  #expect(log.closeReasons == ["pending_expired"])
}

@Test(.timeLimit(.minutes(1))) func aSweepEndsAPendingSessionPastItsLimit() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.pendingSeconds = 5
  let sessions = store(scene, settings, log: log)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  scene.clock.advance(by: 5)
  sessions.sweep()
  #expect(log.closeReasons.isEmpty)
  scene.clock.advance(by: 1)
  sessions.sweep()
  #expect(log.closeReasons == ["pending_expired"])
}

/// A session idle through its limit goes on; one idle longer is closed with a close frame its peer opens.
@Test(.timeLimit(.minutes(1))) func anIdleSessionEndsAfterItsLimit() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  let sessions = store(scene, settings, log: log)
  let session = try openSession(sessions, scene)
  scene.clock.advance(by: 60)
  #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
  scene.clock.advance(by: 61)
  #expect(try exchange(sessions, session) == .closed)
  #expect(log.closeReasons == ["idle"])
  #expect(log.lines("session_closed").first?["frames_out"]?.description == "2")
}

/// However busy, a session ends once older than the total-age limit.
@Test(.timeLimit(.minutes(1))) func aSessionEndsPastItsTotalAge() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  settings.maximumAgeSeconds = 300
  let sessions = store(scene, settings, log: log)
  let session = try openSession(sessions, scene)
  for _ in 0..<5 {
    scene.clock.advance(by: 60)
    #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
  }
  scene.clock.advance(by: 1)
  #expect(try exchange(sessions, session) == .closed)
  #expect(log.closeReasons == ["max_age"])
  #expect(log.lines("session_closed").first?["age_seconds"]?.description == "301")
}

@Test(.timeLimit(.minutes(1))) func aSweepEndsIdleAndOldSessions() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  settings.maximumAgeSeconds = 300
  let sessions = store(scene, settings, log: log)
  let idle = try openSession(sessions, scene)
  let busy = try openSession(sessions, scene)
  for _ in 0..<5 {
    scene.clock.advance(by: 50)
    #expect(try exchange(sessions, busy) == .response(SessionResponse(status: 200)))
    sessions.sweep()
  }
  #expect(log.closeReasons == ["idle"])
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try idle.seal(SessionRequest(method: "GET", path: "/")), from: .direct)
  }
  scene.clock.advance(by: 51)
  sessions.sweep()
  #expect(log.closeReasons == ["idle", "max_age"])
}

// MARK: Roster changes

/// Suspending the peer ends its session at its next frame, and a sweep ends it at once.
@Test(.timeLimit(.minutes(1))) func aChangeToThePeersEntryEndsItsSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let atNextFrame = try openSession(sessions, scene)
  let atSweep = try openSession(sessions, scene)
  let agents = try openSession(sessions, scene, as: Fleet.agent)
  try scene.set(Fleet.laptop, to: .suspended)
  #expect(try exchange(sessions, atNextFrame) == .closed)
  #expect(log.closeReasons == ["roster_entry_changed"])
  sessions.sweep()
  #expect(log.closeReasons == ["roster_entry_changed", "roster_entry_changed"])
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try atSweep.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  }
  // Another identity's session goes on: its entry did not change.
  #expect(try exchange(sessions, agents) == .response(SessionResponse(status: 200)))
}

/// Any change to the peer's entry ends its session, not only its status: here its labels.
@Test(.timeLimit(.minutes(1))) func anyChangeToThePeersEntryEndsItsSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  try scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].labels.append("gpu")
    }
  }
  #expect(try exchange(sessions, session) == .closed)
  #expect(log.closeReasons == ["roster_entry_changed"])
}

@Test(.timeLimit(.minutes(1))) func aNewEpochEndsEverySession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  let pending = try scene.initiator(as: Fleet.agent)
  let (_, finish) = try pending.accept(try sessions.open(pending.hello, as: scene.identity, from: .direct))
  try scene.adopt { $0.epoch += 1 }
  #expect(try exchange(sessions, session) == .closed)
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(finish, from: .direct) }
  #expect(log.closeReasons == ["epoch_changed", "epoch_changed"])
}

/// A roster that leaves the peer's entry and the epoch as they were leaves its session open.
@Test(.timeLimit(.minutes(1))) func aRosterThatChangesNeitherLeavesTheSessionOpen() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  try scene.set(Fleet.phone, to: .suspended)
  sessions.sweep()
  #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
  #expect(log.closeReasons.isEmpty)
}

// MARK: Frames

/// A frame that does not open is refused and its session goes on: anyone who saw a session id can send one.
@Test(.timeLimit(.minutes(1))) func aFrameThatDoesNotOpenLeavesItsSessionAsItWas() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  let frame = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  var altered = frame
  altered[altered.count - 1] ^= 1
  #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(altered, from: .direct) }
  #expect(throws: SessionRefusal.frame(.malformed)) { try sessions.receive(frame.dropLast(), from: .direct) }
  #expect(log.closeReasons.isEmpty)
  #expect(sessions.activeCount == 1)
  guard case .request(_, let inFlight) = try sessions.receive(frame, from: .direct) else {
    Issue.record("the genuine frame did not open")
    return
  }
  let answer = try sessions.respond(
    SessionResponse(status: 200), to: inFlight, fallback: SessionResponse(status: 500))
  #expect(try session.open(answer) == .response(SessionResponse(status: 200)))
  #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
}

/// A refused frame does not count as the session's activity: it neither holds an idle session open nor counts in
/// `frames_in`.
@Test(.timeLimit(.minutes(1))) func aRefusedFrameDoesNotHoldItsSessionOpen() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  let sessions = store(scene, settings, log: log)
  let session = try openSession(sessions, scene)
  var altered = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  altered[altered.count - 1] ^= 1
  for _ in 0..<2 {
    scene.clock.advance(by: 30)
    #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(altered, from: .direct) }
  }
  scene.clock.advance(by: 1)
  guard case .ending(let close) = try sessions.receive(altered, from: .direct) else {
    Issue.record("the session was not ended as idle")
    return
  }
  #expect(try session.open(close) == .closed)
  #expect(log.closeReasons == ["idle"])
  #expect(log.lines("session_closed").first?["frames_in"]?.description == "1")
}

/// A frame that opens and then breaks the rules can come only from the session's peer: it ends the session.
@Test(.timeLimit(.minutes(1))) func aFrameThatOpensAndBreaksTheRulesEndsItsSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  let notARequest = try session.channel.withLock { channel in try channel.seal(.request, Data([0xFF])) }
  #expect(throws: SessionRefusal.frame(.invalidMessage)) { try sessions.receive(notARequest, from: .direct) }
  #expect(log.closeReasons == ["frame_rejected"])
  #expect(sessions.activeCount == 0)
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(
      try session.channel.withLock { channel in
        try channel.seal(.request, #require(SessionRequest(method: "GET", path: "/jobs").encoded))
      }, from: .direct)
  }
}

/// A request frame sealed in `session`'s context whose padding breaks its rules: it opens, then is refused.
private func brokenPadding(_ session: InitiatorSession) throws -> Data {
  let payload = try #require(SessionRequest(method: "GET", path: "/jobs").encoded)
  var plaintext = try #require(SealedBox.padded(payload))
  plaintext[plaintext.count - 1] = 1
  return try session.channel.withLock { channel in
    let header = FrameHeader(type: .request, sessionID: channel.sessionID, counter: UInt32(channel.sent))
    var writer = ByteWriter()
    writer.append(header.encoded)
    writer.appendLong(try channel.sender.seal(plaintext, authenticating: header.encoded))
    channel.sent += 1
    return writer.bytes
  }
}

/// A frame that opens and then breaks the rules of its padding ends its session as the channel did, at once.
@Test(.timeLimit(.minutes(1))) func aFrameThatOpensWithBrokenPaddingEndsItsSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  #expect(throws: SessionRefusal.frame(.invalidPadding)) {
    try sessions.receive(try brokenPadding(session), from: .direct)
  }
  #expect(log.closeReasons == ["frame_rejected"])
  #expect(sessions.activeCount == 0)
}

/// A frame that opens and breaks the rules can come only from the session's peer, and ends its session, so each is
/// raised: a flood of frames that do not open, which anyone can send, does not hide it in their window, nor do they
/// count it among those suppressed.
@Test(.timeLimit(.minutes(1))) func aFrameThatOpensAndBreaksTheRulesIsRaisedEveryTime() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.refusalAlertWindowSeconds = 60
  let sessions = store(scene, settings, log: log)
  let session = try openSession(sessions, scene)
  let other = try openSession(sessions, scene, as: Fleet.agent)
  let third = try openSession(sessions, scene)
  var altered = try third.seal(SessionRequest(method: "GET", path: "/jobs"))
  altered[altered.count - 1] ^= 1
  for _ in 0..<10 {
    #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(altered, from: .direct) }
  }
  let notARequest = try other.channel.withLock { channel in try channel.seal(.request, Data([0xFF])) }
  #expect(throws: SessionRefusal.frame(.invalidMessage)) { try sessions.receive(notARequest, from: .direct) }
  #expect(throws: SessionRefusal.frame(.invalidPadding)) {
    try sessions.receive(try brokenPadding(session), from: .direct)
  }
  let raised = log.alerts("session_frame_rejected")
  #expect(
    raised.map { $0["reason"]?.description } == ["frame_unseal_failed", "invalid_message", "invalid_padding"])
  #expect(raised.map { $0["peer"]?.description } == [Fleet.laptop, Fleet.agent, Fleet.laptop])
  #expect(raised.map { $0["suppressed"]?.description } == ["0", nil, nil])

  scene.clock.advance(by: 60)
  #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(altered, from: .direct) }
  #expect(log.alerts("session_frame_rejected").last?["suppressed"]?.description == "9")
}

/// A response too large for a frame is answered with the fallback instead, and the session goes on.
@Test(.timeLimit(.minutes(1))) func aResponseTooLargeForAFrameIsAnsweredWithTheFallback() throws {
  let scene = try SessionScene()
  let sessions = store(scene, log: CapturedLog())
  let session = try openSession(sessions, scene)
  guard
    case .request(_, let inFlight) = try sessions.receive(
      try session.seal(SessionRequest(method: "GET", path: "/")), from: .direct)
  else { throw SessionSceneError.unexpected("no request") }
  let huge = SessionResponse(status: 200, contentType: "application/json", body: Data(count: 4 << 20))
  let answer = try sessions.respond(huge, to: inFlight, fallback: SessionResponse(status: 500))
  #expect(try session.open(answer) == .response(SessionResponse(status: 500)))
  #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
}

// MARK: Limits

/// At its own limit, an identity's longest-idle session is ended to make room, whether pending or open.
@Test(.timeLimit(.minutes(1))) func atItsLimitAnIdentitysLongestIdleSessionIsEvicted() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 2
  let sessions = store(scene, settings, log: log)
  let oldest = try openSession(sessions, scene)
  scene.clock.advance(by: 1)
  let used = try openSession(sessions, scene)
  scene.clock.advance(by: 1)
  #expect(try exchange(sessions, used) == .response(SessionResponse(status: 200)))
  _ = try openSession(sessions, scene)
  #expect(log.closeReasons == ["evicted"])
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try oldest.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  }
  #expect(try exchange(sessions, used) == .response(SessionResponse(status: 200)))
  // Another identity is not held to the laptop's limit.
  _ = try openSession(sessions, scene, as: Fleet.agent)
  _ = try openSession(sessions, scene, as: Fleet.agent)
  #expect(log.closeReasons == ["evicted"])
}

/// At its limit, a hello ends the identity's oldest pending session before any open one, however long that open one
/// has been idle: a pending session carries no request, and its client gave up on it when it sent another hello. The
/// pending sessions still count toward the limit, and the one left still opens.
@Test(.timeLimit(.minutes(1))) func atItsLimitAHelloEndsTheOldestPendingSessionBeforeAnOpenOne() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 3
  let sessions = store(scene, settings, log: log)
  let idle = try openSession(sessions, scene)
  scene.clock.advance(by: 1)
  let older = try scene.initiator()
  _ = try sessions.open(older.hello, as: scene.identity, from: .direct)
  scene.clock.advance(by: 1)
  let newer = try scene.initiator()
  let accept = try sessions.open(newer.hello, as: scene.identity, from: .direct)
  scene.clock.advance(by: 1)
  _ = try openSession(sessions, scene)
  #expect(log.closeReasons == ["evicted"])
  #expect(log.lines("session_closed").first?["session_id"]?.description == older.sessionID.description)
  #expect(try exchange(sessions, idle) == .response(SessionResponse(status: 200)))
  let (session, finish) = try newer.accept(accept)
  guard case .opened = try sessions.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
  #expect(log.closeReasons == ["evicted"])
}

/// Pending sessions are ended in the order the store took them, not by the whole second of their accepts: of two held
/// within one second, the hello at the limit ends the first. Repeated, as session ids would settle a tie at random.
@Test(.timeLimit(.minutes(1))) func pendingSessionsTakenInOneSecondAreEndedInTheOrderTaken() throws {
  for attempt in 1...16 {
    let scene = try SessionScene()
    let log = CapturedLog()
    var settings = SessionSettings()
    settings.perIdentity = 2
    let sessions = store(scene, settings, log: log)
    let first = try scene.initiator()
    _ = try sessions.open(first.hello, as: scene.identity, from: .direct)
    _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
    _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
    #expect(log.closeReasons == ["evicted"], "\(attempt)")
    #expect(
      log.lines("session_closed").first?["session_id"]?.description == first.sessionID.description,
      "\(attempt)")
  }
}

/// A read the store took and has not answered: its request in flight.
private func takeRequest(_ store: SessionStore, _ session: InitiatorSession) throws -> SessionExchange {
  guard
    case .request(_, let exchange) = try store.receive(
      try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  else { throw SessionSceneError.unexpected("no request") }
  return exchange
}

/// Whether `exchange` has been withdrawn, from now on.
private func withdrawal(of exchange: SessionExchange) -> @Sendable () -> Bool {
  let withdrawn = Mutex(false)
  exchange.withdrawal.onWithdrawal { withdrawn.withLock { $0 = true } }
  return { withdrawn.withLock { $0 } }
}

/// At its limit, a hello ends the identity's longest-idle session of those with no request in flight: one whose
/// request is still being answered, as a claim waiting for work is, is spared however long ago its frame came, and its
/// request is not withdrawn.
@Test(.timeLimit(.minutes(1))) func atItsLimitAHelloSparesASessionWhoseRequestIsInFlight() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 2
  let sessions = store(scene, settings, log: log)
  let claiming = try openSession(sessions, scene)
  let claim = try takeRequest(sessions, claiming)
  let withdrawn = withdrawal(of: claim)
  scene.clock.advance(by: 1)
  let stale = try openSession(sessions, scene)
  scene.clock.advance(by: 1)
  _ = try openSession(sessions, scene)
  #expect(log.closeReasons == ["evicted"])
  #expect(log.lines("session_closed").first?["session_id"]?.description == stale.sessionID.description)
  #expect(!withdrawn())
  let answer = try sessions.respond(
    SessionResponse(status: 200), to: claim, fallback: SessionResponse(status: 500))
  #expect(try claiming.open(answer) == .response(SessionResponse(status: 200)))
}

/// At its limit with a request in flight in each of its sessions, a hello still ends the identity's longest-idle one,
/// so the identity is never locked out by its own requests; the request of the session it ends is withdrawn.
@Test(.timeLimit(.minutes(1))) func atItsLimitWithEveryRequestInFlightTheLongestIdleSessionIsEvicted() throws
{
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 2
  let sessions = store(scene, settings, log: log)
  let older = try openSession(sessions, scene)
  let olderRequest = try takeRequest(sessions, older)
  let withdrawn = withdrawal(of: olderRequest)
  scene.clock.advance(by: 1)
  let newer = try openSession(sessions, scene)
  let newerRequest = try takeRequest(sessions, newer)
  scene.clock.advance(by: 1)
  _ = try openSession(sessions, scene)
  #expect(log.closeReasons == ["evicted"])
  #expect(log.lines("session_closed").first?["session_id"]?.description == older.sessionID.description)
  #expect(withdrawn())
  #expect(throws: SessionRefusal.unknown) {
    try sessions.respond(
      SessionResponse(status: 200), to: olderRequest, fallback: SessionResponse(status: 500))
  }
  let answer = try sessions.respond(
    SessionResponse(status: 200), to: newerRequest, fallback: SessionResponse(status: 500))
  #expect(try newer.open(answer) == .response(SessionResponse(status: 200)))
}

/// How a request in flight ends.
enum RequestEnd: String, CaseIterable, Sendable {
  /// Its response is sealed, as a claim's is once its wait runs out or it is offered a job.
  case answered
  /// The response does not fit a frame, and the fallback is sealed instead.
  case answeredWithFallback
  /// Withdrawn as its connection closed or its task was canceled: its session is abandoned.
  case abandoned
  /// The peer's `close` arrives while it is answered.
  case peerClosed
  /// Its session passes its maximum age while it is answered.
  case maximumAge
}

/// However its request ends, a session no longer counts as having one in flight: one still held is the longest-idle
/// again, and the next hello at the limit ends it; one the end took with it is gone, and its request withdrawn.
@Test(.timeLimit(.minutes(1)), arguments: RequestEnd.allCases)
func aSessionWhoseRequestEndedHasNoneInFlight(end: RequestEnd) throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 2
  settings.maximumAgeSeconds = 300
  let sessions = store(scene, settings, log: log)
  let session = try openSession(sessions, scene)
  let request = try takeRequest(sessions, session)
  let withdrawn = withdrawal(of: request)
  switch end {
  case .answered:
    _ = try sessions.respond(
      SessionResponse(status: 200), to: request, fallback: SessionResponse(status: 500))
  case .answeredWithFallback:
    let huge = SessionResponse(status: 200, contentType: "application/json", body: Data(count: 4 << 20))
    _ = try sessions.respond(huge, to: request, fallback: SessionResponse(status: 500))
  case .abandoned:
    sessions.abandon(request)
  case .peerClosed:
    guard case .closed = try sessions.receive(try #require(session.close()), from: .direct) else {
      throw SessionSceneError.unexpected("not closed")
    }
  case .maximumAge:
    scene.clock.advance(by: 301)
    sessions.sweep()
  }
  let ended: [String] =
    switch end {
    case .answered, .answeredWithFallback: []
    case .abandoned: ["exchange_abandoned"]
    case .peerClosed: ["peer_closed"]
    case .maximumAge: ["max_age"]
    }
  #expect(log.closeReasons == ended, "\(end)")
  scene.clock.advance(by: 1)
  let newer = try openSession(sessions, scene)
  scene.clock.advance(by: 1)
  _ = try openSession(sessions, scene)
  let held = ended.isEmpty
  #expect(log.closeReasons == ended + (held ? ["evicted"] : []), "\(end)")
  if held {
    #expect(log.lines("session_closed").last?["session_id"]?.description == session.sessionID.description)
  }
  #expect(withdrawn() == !held, "\(end)")
  #expect(try exchange(sessions, newer) == .response(SessionResponse(status: 200)), "\(end)")
}

/// A session whose next request was taken after the response to the one before was sealed, before the store recorded
/// that response as sent, `races` times in a row: what a client that breaks the protocol brings about by sealing its
/// next request without opening the response, and sending it until it lands there. A stock initiator refuses to seal
/// while it waits for a response, so the client's channel is set as if it had stopped waiting. `beforeTaking` runs
/// before each such request is taken; the request taken last is returned.
private func requestTakenAsTheOneBeforeIsAnswered(
  _ scene: SessionScene, _ settings: SessionSettings, log: CapturedLog, races: Int = 1,
  beforeTaking: @escaping @Sendable () -> Void = {}, elapsed: (@Sendable () -> Duration)? = nil
) throws -> (store: SessionStore, session: InitiatorSession, next: SessionExchange) {
  let racing = Mutex<(store: SessionStore, session: InitiatorSession)?>(nil)
  let next = Mutex<Result<SessionExchange, any Error>?>(nil)
  let sessions = store(
    scene, settings, log: log,
    interleaving: SessionStore.Interleaving(afterResponseSealed: {
      guard let racing = racing.withLock({ $0.take() }) else { return }
      beforeTaking()
      racing.session.channel.withLock { $0.exchanging = false }
      next.withLock { $0 = Result { try takeRequest(racing.store, racing.session) } }
    }),
    elapsed: elapsed)
  let session = try openSession(sessions, scene)
  var request = try takeRequest(sessions, session)
  for _ in 0..<races {
    racing.withLock { $0 = (sessions, session) }
    _ = try sessions.respond(
      SessionResponse(status: 200), to: request, fallback: SessionResponse(status: 500))
    request = try #require(next.withLock { $0.take() }).get()
  }
  return (sessions, session, request)
}

/// A request taken as the one before it is answered stays in flight once that answer is recorded: its session is not
/// idle while it is answered, and only its own response clears it.
@Test(.timeLimit(.minutes(1))) func aRequestTakenAsTheOneBeforeIsAnsweredStaysInFlight() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.idleSeconds = 60
  let (sessions, _, next) = try requestTakenAsTheOneBeforeIsAnswered(scene, settings, log: log)
  let withdrawn = withdrawal(of: next)
  scene.clock.advance(by: 61)
  sessions.sweep()
  #expect(log.closeReasons.isEmpty)
  #expect(!withdrawn())
  _ = try sessions.respond(SessionResponse(status: 200), to: next, fallback: SessionResponse(status: 500))
  scene.clock.advance(by: 61)
  sessions.sweep()
  #expect(log.closeReasons == ["idle"])
  #expect(!withdrawn())
}

/// A response recorded after the next request was taken leaves its session's frame time at that request's opening, never
/// before it: a request that opens within the liveness window after that one is recent, though it opened outside the
/// window after the response was sealed.
@Test(.timeLimit(.minutes(1))) func aResponseRecordedAsTheNextRequestIsTakenKeepsTheFrameTime() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let monotonic = Mutex(Duration.zero)
  let (_, _, next) = try requestTakenAsTheOneBeforeIsAnswered(
    scene, SessionSettings(), log: log, races: 2,
    beforeTaking: { monotonic.withLock { $0 += JobObjects.heartbeatFreshness } },
    elapsed: { monotonic.withLock { $0 } })
  #expect(next.recent)
}

/// Ending a session whose request was taken as the one before it was answered withdraws that request, as it does any
/// request in flight, such as a claim waiting for work.
@Test(.timeLimit(.minutes(1))) func endingASessionWithdrawsARequestTakenAsTheOneBeforeIsAnswered() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let (sessions, session, next) = try requestTakenAsTheOneBeforeIsAnswered(scene, SessionSettings(), log: log)
  let withdrawn = withdrawal(of: next)
  guard case .closed = try sessions.receive(try #require(session.close()), from: .direct) else {
    throw SessionSceneError.unexpected("not closed")
  }
  #expect(log.closeReasons == ["peer_closed"])
  #expect(withdrawn())
  #expect(throws: SessionRefusal.unknown) {
    try sessions.respond(SessionResponse(status: 200), to: next, fallback: SessionResponse(status: 500))
  }
}

/// No more sessions are held than the total limit, pending ones included, nor more pending than their own limit.
@Test(.timeLimit(.minutes(1))) func helloesBeyondTheTotalOrPendingLimitAreRefused() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 16
  settings.total = 16
  settings.pending = 16
  let sessions = store(scene, settings, log: log)
  // The total limit alone: eight open and eight pending, with room for more pending.
  for _ in 0..<8 { _ = try openSession(sessions, scene) }
  for _ in 0..<8 {
    _ = try sessions.open(try scene.initiator(as: Fleet.agent).hello, as: scene.identity, from: .direct)
  }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator(as: Fleet.otherAgent).hello, as: scene.identity, from: .direct)
  }
  #expect(log.lines("session_capacity_reached").map { $0["limit"]?.description } == ["sessions_total"])
  // Once the pending ones lapse, there is room again.
  scene.clock.advance(by: 31)
  _ = try sessions.open(try scene.initiator(as: Fleet.otherAgent).hello, as: scene.identity, from: .direct)

  // The pending limit alone, with room in the total.
  let pendingLog = CapturedLog()
  settings.total = 256
  settings.pending = 8
  let pendingOnly = store(scene, settings, log: pendingLog)
  for _ in 0..<8 { _ = try pendingOnly.open(try scene.initiator().hello, as: scene.identity, from: .direct) }
  #expect(throws: SessionRefusal.capacity) {
    try pendingOnly.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity, from: .direct)
  }
  #expect(
    pendingLog.lines("session_capacity_reached").map { $0["limit"]?.description } == ["sessions_pending"])
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["capacity"])
  #expect(pendingLog.lines("session_refused").last?["peer"]?.description == Fleet.phone)
}

/// A stop ends every session, each logged.
@Test(.timeLimit(.minutes(1))) func closingAllEndsEverySession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let open = try openSession(sessions, scene)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  sessions.closeAll(.shutdown)
  #expect(log.closeReasons == ["shutdown", "shutdown"])
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try open.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  }
}

// MARK: Settings

/// The idle and total-age limits are the decided ceilings: configuration can only tighten them.
@Test(.timeLimit(.minutes(1))) func theIdleAndAgeLimitsAreCeilings() {
  let defaults = SessionSettings()
  for setting in SessionSettings.settings {
    #expect(setting.range.contains(defaults[keyPath: setting.keyPath]), "\(setting.name)")
  }
  let ceilings = SessionSettings.settings.filter {
    ["session_idle_seconds", "session_max_age_seconds"].contains($0.name)
  }
  #expect(ceilings.map(\.range.upperBound) == [3_600, 43_200])
  #expect(ceilings.map { defaults[keyPath: $0.keyPath] } == [3_600, 43_200])
}

// MARK: Services

/// A store for the model service answers a hello whose audience is the roster id it answers as, and carries the
/// session; it refuses a hello addressed to the coordinator. A store made without a service is the coordinator's, and
/// refuses the model service's hello.
@Test(.timeLimit(.minutes(1))) func aModelServiceStoreAnswersItsOwnAudienceOnly() throws {
  let scene = try SessionScene()
  try scene.adopt { document in
    document.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
    }
  }
  let trust = try scene.current
  let gateway = SessionIdentity(id: Fleet.linux, key: scene.fleet.key(Fleet.linux))
  func hello(_ service: ResponderService, to responder: String) throws -> SessionInitiator {
    try SessionInitiator(
      identity: SessionIdentity(id: Fleet.laptop, key: scene.fleet.key(Fleet.laptop)), responder: responder,
      service: service, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen, clock: scene.clock)
  }
  func store(_ service: ResponderService?) -> SessionStore {
    let roster = scene.roster
    let logger = Logger(label: "test") { _ in CapturedLog() }
    let instruments = sessionInstruments(logger)
    let clock = scene.clock
    guard let service else {
      return SessionStore(
        settings: SessionSettings(), clock: clock, signingClock: clock, roster: { roster.current },
        replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
        logger: logger, frameFreshness: JobObjects.heartbeatFreshness)
    }
    return SessionStore(
      settings: SessionSettings(), clock: clock, signingClock: clock, roster: { roster.current },
      replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
      logger: logger, frameFreshness: JobObjects.heartbeatFreshness, service: service)
  }

  let model = store(.model)
  let routed = try hello(.model, to: Fleet.linux)
  let (session, finish) = try routed.accept(try model.open(routed.hello, as: gateway, from: .direct))
  guard case .opened = try model.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  #expect(try exchange(model, session) == .response(SessionResponse(status: 200)))
  #expect(throws: SessionRefusal.handshake(.object(.wrongAudience))) {
    try model.open(try hello(.coordinator, to: Fleet.linux).hello, as: gateway, from: .direct)
  }
  #expect(throws: SessionRefusal.handshake(.object(.wrongAudience))) {
    try store(nil).open(try hello(.model, to: Fleet.linux).hello, as: gateway, from: .direct)
  }
}

/// Every hello case of the session vectors (spec/vectors/session.json), its hellos given byte for byte to a store for
/// the case's service, comes out as the vectors say. The coordinator's cases go to a store made without a service, so
/// the coordinator's store refuses and accepts exactly as before.
@Test(.timeLimit(.minutes(1))) func aStoreChecksTheSessionVectorsHellosAsSpecified() throws {
  let file = try JSONDecoder().decode(
    HelloVectors.self,
    from: Data(
      contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("spec/vectors/session.json")))
  let clock = ManualClock(file.now)
  let logger = Logger(label: "test") { _ in CapturedLog() }
  let instruments = sessionInstruments(logger)
  var checked: [String: Int] = [:]
  for vectorCase in file.cases where vectorCase.side == "hello" {
    let roster = try file.roster(adding: vectorCase.roster, clock: clock)
    let trust = RosterHolder.Trust(roster: roster, highestEpochSeen: roster.document.epoch)
    let identity = SessionIdentity(
      id: vectorCase.responder ?? file.responder, key: try SoftwareCompositeSigningKey())
    let replayStore = InMemoryReplayStore()
    let store: SessionStore
    switch vectorCase.service {
    case nil:
      store = SessionStore(
        settings: SessionSettings(), clock: clock, signingClock: clock, roster: { trust },
        replayStore: replayStore, metrics: instruments.metrics, alerts: instruments.alerts, logger: logger,
        frameFreshness: JobObjects.heartbeatFreshness)
    case let named?:
      store = SessionStore(
        settings: SessionSettings(), clock: clock, signingClock: clock, roster: { trust },
        replayStore: replayStore, metrics: instruments.metrics, alerts: instruments.alerts, logger: logger,
        frameFreshness: JobObjects.heartbeatFreshness,
        service: try #require(ResponderService(rawValue: named)))
    }
    checked[vectorCase.service ?? "default", default: 0] += 1
    for step in vectorCase.steps {
      let hello = try #require(file.objects[step.object].flatMap { Data(base64Encoded: $0) })
      let result: String
      do {
        _ = try store.open(hello, as: identity, from: .direct)
        result = "accepted"
      } catch {
        guard case .handshake(let rejection) = error else { throw error }
        result = rejection.reason
      }
      #expect(result == step.expect, "\(vectorCase.name): \(step.object)")
    }
  }
  #expect(checked["default", default: 0] > 0 && checked["model", default: 0] > 0, "\(checked)")
}

/// The hello cases of the session vectors, and what accepting their rosters needs.
private struct HelloVectors: Decodable {
  struct Case: Decodable {
    let name: String
    let side: String
    let responder: String?
    let service: String?
    let roster: String?
    let steps: [Step]
  }

  struct Step: Decodable {
    let object: String
    let expect: String
  }

  let fleetID: UUID
  let now: Int64
  let developmentPublicKey: String
  let rosters: [String]
  let responder: String
  let objects: [String: String]
  let cases: [Case]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case now
    case developmentPublicKey = "development_public_key"
    case rosters, responder, objects, cases
  }

  /// The rosters accepted in order under development trust, then `extra` if given, at a fixed engine version, as the
  /// vectors' own check accepts them.
  func roster(adding extra: String?, clock: ManualClock) throws -> VerifiedRoster {
    let verifier = RosterVerifier(
      fleetID: fleetID, audiences: [RosterVerifier.audience],
      trust: .insecureDevelopment(
        developmentKey: try CompositePublicKey(
          rawRepresentation: try #require(Data(base64Encoded: developmentPublicKey)))),
      consoleOnlyPermissions: ["roster.change"], clock: clock, replayStore: InMemoryReplayStore(),
      engineVersion: try #require(SemanticVersion("0.1.1")))
    var current: VerifiedRoster?
    for name in rosters + [extra].compactMap({ $0 }) {
      let encoded = try #require(objects[name].flatMap { Data(base64Encoded: $0) })
      current = try verifier.verify(encoded, current: current, highestEpochSeen: current?.document.epoch ?? 0)
    }
    return try #require(current)
  }
}

// MARK: Observability

/// The alerts raised, as `(message, metadata)`: what the coordinator logs at warning.
extension CapturedLog {
  fileprivate func alerts(_ message: String) -> [Logger.Metadata] {
    all.filter { $0.0 == .warning && $0.1 == message }.map(\.2)
  }
}

/// Every hello the table takes is counted once: opened at its finish, refused for a finish that fails, or unfinished
/// when its session ends pending, at its finish past its wait, in a sweep, or as every session closes.
@Test(.timeLimit(.minutes(1))) func everyHelloTheTableTakesIsCountedOnce() throws {
  let scene = try SessionScene()
  var settings = SessionSettings()
  settings.pendingSeconds = 5
  let sessions = store(scene, settings, log: CapturedLog())
  func take(as id: String) throws -> Data {
    let handshake = try scene.initiator(as: id)
    return try handshake.accept(try sessions.open(handshake.hello, as: scene.identity, from: .direct)).1
  }
  _ = try sessions.receive(try take(as: Fleet.laptop), from: .direct)
  var forged = try take(as: Fleet.agent)
  forged[forged.count - 1] ^= 0x01
  #expect(throws: SessionRefusal.self) { try sessions.receive(forged, from: .direct) }
  let late = try take(as: Fleet.agent)
  _ = try take(as: Fleet.phone)
  scene.clock.advance(by: 6)
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(late, from: .direct) }
  sessions.sweep()
  _ = try take(as: Fleet.phone)
  sessions.closeAll(.shutdown)
  #expect(
    sessions.metrics.series(MetricCatalog.handshakesTotal) == [
      ["result": "opened"]: 1, ["result": "refused"]: 1, ["result": "unfinished"]: 3,
    ])
}

@Test(.timeLimit(.minutes(1))) func handshakesAndRejectsAreCounted() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  #expect(sessions.metrics.series(MetricCatalog.handshakesTotal).isEmpty)
  #expect(sessions.activeCount == 0)
  let handshake = try scene.initiator()
  let (session, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  #expect(sessions.activeCount == 0)
  _ = try sessions.receive(finish, from: .direct)
  _ = try openSession(sessions, scene, as: Fleet.agent)
  #expect(sessions.activeCount == 2)
  #expect(throws: SessionRefusal.self) {
    try sessions.open(handshake.hello, as: scene.identity, from: .direct)
  }
  #expect(throws: SessionRefusal.self) { try sessions.receive(Data([1, 2, 3]), from: .direct) }
  var altered = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  altered[altered.count - 1] ^= 1
  #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(altered, from: .direct) }
  #expect(sessions.activeCount == 2)

  let metrics = sessions.metrics
  #expect(
    metrics.series(MetricCatalog.handshakesTotal) == [["result": "opened"]: 2, ["result": "refused"]: 1])
  #expect(metrics.observations(MetricCatalog.handshakeSeconds).count == 2)
  #expect(
    metrics.series(MetricCatalog.envelopeRejectsTotal) == [
      ["reason": "replayed"]: 1, ["reason": "malformed_frame"]: 1, ["reason": "frame_unseal_failed"]: 1,
    ])
  #expect(metrics.value(MetricCatalog.replayRejectsTotal) == 1)
}

/// A frame refused in an open session is raised, with the session it named, at most once per window whatever session
/// it names, as anyone who saw a session id can send one as often as they like; each is counted. A frame of no session
/// is not raised.
@Test(.timeLimit(.minutes(1))) func aFrameRejectedInAnOpenSessionIsRaisedOncePerWindow() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.refusalAlertWindowSeconds = 60
  let sessions = store(scene, settings, log: log)
  let session = try openSession(sessions, scene)
  let other = try openSession(sessions, scene, as: Fleet.agent)
  #expect(throws: SessionRefusal.self) { try sessions.receive(Data([1, 2, 3]), from: .direct) }
  #expect(log.alerts("session_frame_rejected").isEmpty)
  var altered = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  altered[altered.count - 1] ^= 1
  var otherAltered = try other.seal(SessionRequest(method: "GET", path: "/jobs"))
  otherAltered[otherAltered.count - 1] ^= 1
  for _ in 0..<50 {
    #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(altered, from: .direct) }
    #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(otherAltered, from: .direct) }
  }
  let raised = try #require(log.alerts("session_frame_rejected").first)
  #expect(raised["session_id"]?.description == session.sessionID.description)
  #expect(raised["peer"]?.description == Fleet.laptop)
  #expect(raised["reason"]?.description == "frame_unseal_failed")
  #expect(raised["suppressed"]?.description == "0")
  #expect(raised["alert"]?.description == "true")
  #expect(log.alerts("session_frame_rejected").count == 1)
  #expect(
    sessions.metrics.series(MetricCatalog.envelopeRejectsTotal)
      == [["reason": "malformed_frame"]: 1, ["reason": "frame_unseal_failed"]: 100])

  scene.clock.advance(by: 59)
  #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(otherAltered, from: .direct) }
  #expect(log.alerts("session_frame_rejected").count == 1)
  scene.clock.advance(by: 1)
  #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(otherAltered, from: .direct) }
  let next = try #require(log.alerts("session_frame_rejected").last)
  #expect(next["peer"]?.description == Fleet.agent)
  #expect(next["suppressed"]?.description == "100")
  #expect(sessions.metrics.series(MetricCatalog.alertsTotal) == [["alert": "session_frame_rejected"]: 2])
}

/// More refused handshakes than the threshold within the window raise one alert per window.
@Test(.timeLimit(.minutes(1))) func handshakeRefusalsPastTheThresholdInTheWindowAreRaisedOncePerWindow()
  throws
{
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.refusalAlertThreshold = 5
  settings.refusalAlertWindowSeconds = 60
  let sessions = store(scene, settings, log: log)
  func refuse(_ count: Int) {
    for _ in 0..<count {
      #expect(throws: SessionRefusal.self) {
        try sessions.open(Data("hello".utf8), as: scene.identity, from: .direct)
      }
    }
  }
  refuse(5)
  #expect(log.alerts("session_handshake_refusals").isEmpty)
  refuse(1)
  let raised = try #require(log.alerts("session_handshake_refusals").first)
  #expect(raised["threshold"]?.description == "5")
  #expect(raised["window_seconds"]?.description == "60")
  refuse(20)
  #expect(log.alerts("session_handshake_refusals").count == 1)
  // A window on, the refusals are counted afresh, so only as many as the threshold raise nothing.
  scene.clock.advance(by: 61)
  refuse(5)
  #expect(log.alerts("session_handshake_refusals").count == 1)
  refuse(1)
  #expect(log.alerts("session_handshake_refusals").count == 2)
  // Spread thinner than the threshold per window, refusals raise nothing more.
  for _ in 0..<10 {
    scene.clock.advance(by: 15)
    refuse(1)
  }
  #expect(log.alerts("session_handshake_refusals").count == 2)
}

/// Reaching the limit of sessions held is raised once, and again only after a hello is held once more.
@Test(.timeLimit(.minutes(1))) func reachingTheSessionLimitIsRaisedOnceUntilThereIsRoomAgain() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.pending = 8
  settings.perIdentity = 16
  let sessions = store(scene, settings, log: log)
  for _ in 0..<8 { _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct) }
  for _ in 0..<3 {
    #expect(throws: SessionRefusal.capacity) {
      try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
    }
  }
  let raised = try #require(log.alerts("session_capacity_reached").first)
  #expect(raised["limit"]?.description == "sessions_pending")
  #expect(raised["value"]?.description == "8")
  #expect(log.alerts("session_capacity_reached").count == 1)
  scene.clock.advance(by: 31)
  sessions.sweep()
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  for _ in 0..<7 { _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct) }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  }
  #expect(log.alerts("session_capacity_reached").count == 2)
}

/// A hello signed under a suite below the roster's floor is raised once per refusal window, with the number
/// suppressed since: the refusal is checked before the signature, so anyone can cause it. No roster sets a floor above
/// the one suite supported yet, so the alarm is checked alone.
@Test(.timeLimit(.minutes(1))) func aHelloBelowTheSuiteFloorIsRaisedOncePerWindow() {
  var alarms = SessionAlarms(SessionSettings())
  #expect(alarms.suiteBelowFloor(at: 100) == 0)
  #expect(alarms.suiteBelowFloor(at: 120) == nil)
  #expect(alarms.suiteBelowFloor(at: 159) == nil)
  #expect(alarms.suiteBelowFloor(at: 160) == 2)
  #expect(alarms.suiteBelowFloor(at: 161) == nil)
}

/// The hello refusals windowed are capped at a number of (signer, reason) pairs, however many signers send: one more
/// ends the pair let through longest ago, which is then logged again.
@Test(.timeLimit(.minutes(1))) func helloRefusalWindowsAreCapped() {
  var alarms = SessionAlarms(SessionSettings())
  let keys = SessionAlarms.helloRefusalKeys
  #expect(keys == 1_024)
  for index in 0..<keys { _ = alarms.helloRefusalLogged("replayed", peer: "id-\(index)", at: 100) }
  #expect(alarms.helloRefusalLogged("replayed", peer: "id-0", at: 101) == nil)
  #expect(alarms.helloRefusalLogged("replayed", peer: "id-\(keys)", at: 101) == 0)
  #expect(alarms.helloRefusalLogged("replayed", peer: "id-0", at: 102) == 0)
  #expect(alarms.helloRefusalLogged("expired", peer: "id-0", at: 102) == 0)
  #expect(alarms.helloRefusalLogged("expired", peer: nil, at: 102) == 0)
}

/// Refusals counted, and an alert raised, at a time a clock that ran ahead read count for nothing once a reset took
/// it back: the alert is raised again for refusals after the reset, not held off until true time reaches the old.
@Test(.timeLimit(.minutes(1))) func handshakeRefusalsDatedAheadOfTheClockAreForgotten() {
  var settings = SessionSettings()
  settings.refusalAlertThreshold = 5
  var alarms = SessionAlarms(settings)
  for second in 0..<6 { _ = alarms.refusal(at: 10_000 + Int64(second)) }
  var raised: [Bool] = []
  for second in 0...5 { raised.append(alarms.refusal(at: 8_200 + Int64(second))) }
  #expect(raised == [false, false, false, false, false, true])
}

/// No session line carries a key, a frame's plaintext or anything but the fields documented.
@Test(.timeLimit(.minutes(1))) func sessionLinesCarryOnlyTheirFields() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  _ = try exchange(sessions, session)
  _ = try sessions.receive(try #require(session.close()), from: .direct)
  #expect(throws: SessionRefusal.self) {
    try sessions.open(Data("hello".utf8), as: scene.identity, from: .direct)
  }
  let fields: [String: Set<String>] = [
    "session_opened": ["session_id", "peer", "kind", "roster_version", "handshake_ms"],
    "session_closed": ["session_id", "peer", "reason", "frames_in", "frames_out", "age_seconds"],
    "session_refused": ["reason", "peer", "suppressed"],
  ]
  #expect(Set(log.all.map(\.1)) == Set(fields.keys))
  for (level, message, metadata) in log.all {
    #expect(Set(metadata.keys).isSubset(of: fields[message] ?? []), "\(message)")
    #expect(level == (message == "session_refused" ? .notice : .info), "\(message)")
  }
}

/// A store given a per-identity limit of none, which no application allows, still never traps: it ends every
/// session of the signer to make room, and holds the new one.
@Test(.timeLimit(.minutes(1))) func aPerIdentityLimitOfNoneDoesNotTrap() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 0
  let sessions = store(scene, settings, log: log)
  _ = try openSession(sessions, scene)
  _ = try openSession(sessions, scene)
  #expect(log.closeReasons == ["evicted"])
}

/// A hello refused for capacity ends none of its signer's sessions: eviction makes room only for a hello that is
/// then held.
@Test(.timeLimit(.minutes(1))) func aHelloRefusedForCapacityEvictsNothing() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 1
  settings.pending = 2
  let sessions = store(scene, settings, log: log)
  let laptop = try openSession(sessions, scene)
  for id in [Fleet.agent, Fleet.otherAgent] {
    _ = try sessions.open(try scene.initiator(as: id).hello, as: scene.identity, from: .direct)
  }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  }
  #expect(log.closeReasons.isEmpty)
  #expect(try exchange(sessions, laptop) == .response(SessionResponse(status: 200)))
}

/// A replay store that holds nothing, so the same hello verifies twice.
private final class ForgetfulReplayStore: ReplayStore {
  func contains(_ key: ReplayKey, at now: Date) throws -> Bool { false }
  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool { true }
}

/// Should a hello's session id ever be held already, the hello is refused, and the session held is untouched.
@Test(.timeLimit(.minutes(1))) func aHelloForASessionIdHeldAlreadyIsRefused() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log, replayStore: ForgetfulReplayStore())
  let handshake = try scene.initiator()
  let accept = try sessions.open(handshake.hello, as: scene.identity, from: .direct)
  #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
    try sessions.open(handshake.hello, as: scene.identity, from: .direct)
  }
  let (session, finish) = try handshake.accept(accept)
  guard case .opened = try sessions.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  #expect(try exchange(sessions, session) == .response(SessionResponse(status: 200)))
}

/// A hello's sweep is made under the roster held when it runs, not the one the hello was checked under.
@Test(.timeLimit(.minutes(1))) func aHellosSweepIsMadeUnderTheCurrentRoster() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let suspendAgent = Mutex(false)
  let sessions = store(
    scene, log: log,
    interleaving: SessionStore.Interleaving(afterHelloChecked: {
      guard suspendAgent.withLock({ $0 }) else { return }
      try? scene.set(Fleet.agent, to: .suspended)
    }))
  _ = try openSession(sessions, scene, as: Fleet.agent)
  suspendAgent.withLock { $0 = true }
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  #expect(log.closeReasons == ["roster_entry_changed"])
  #expect(log.lines("session_closed").first?["peer"]?.description == Fleet.agent)
}

/// A pending session ended while its finish is being checked, by a stop or by its signer's next hello, stays ended:
/// the finish is answered as for a session not held, and nothing is opened.
@Test(.timeLimit(.minutes(1))) func aFinishRacingTheEndOfItsPendingSessionOpensNothing() throws {
  for ending in ["closeAll", "eviction"] {
    let scene = try SessionScene()
    let log = CapturedLog()
    var settings = SessionSettings()
    settings.perIdentity = 1
    let held = Mutex<SessionStore?>(nil)
    let sessions = store(
      scene, settings, log: log,
      interleaving: SessionStore.Interleaving(afterFinishOpened: {
        guard let sessions = held.withLock({ $0 }) else { return }
        if ending == "closeAll" {
          sessions.closeAll(.shutdown)
        } else {
          _ = try? sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
        }
      }))
    held.withLock { $0 = sessions }
    let handshake = try scene.initiator()
    let (session, finish) = try handshake.accept(
      try sessions.open(handshake.hello, as: scene.identity, from: .direct))
    #expect(throws: SessionRefusal.unknown, "\(ending)") { try sessions.receive(finish, from: .direct) }
    #expect(sessions.activeCount == 0, "\(ending)")
    #expect(log.lines("session_opened").isEmpty, "\(ending)")
    #expect(log.closeReasons == [ending == "closeAll" ? "shutdown" : "evicted"], "\(ending)")
    #expect(throws: SessionRefusal.unknown, "\(ending)") {
      try sessions.receive(try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
    }
    // The hello, whose session ended pending, is counted once, as unfinished, and the eviction's own hello not yet.
    #expect(
      sessions.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 1], "\(ending)")
  }
}

/// A finish refused while its pending session ends some other way counts its hello once: as unfinished, by the end
/// that came first, and not again as refused.
@Test(.timeLimit(.minutes(1))) func aRefusedFinishRacingTheEndOfItsPendingSessionCountsItsHelloOnce() throws {
  for ending in ["closeAll", "eviction", "sweep"] {
    let scene = try SessionScene()
    var settings = SessionSettings()
    settings.perIdentity = 1
    settings.pendingSeconds = 5
    let held = Mutex<SessionStore?>(nil)
    let sessions = store(
      scene, settings, log: CapturedLog(),
      interleaving: SessionStore.Interleaving(afterFinishRefused: {
        guard let sessions = held.withLock({ $0 }) else { return }
        switch ending {
        case "closeAll": sessions.closeAll(.shutdown)
        case "eviction":
          _ = try? sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
        default:
          scene.clock.advance(by: 6)
          sessions.sweep()
        }
      }))
    held.withLock { $0 = sessions }
    let handshake = try scene.initiator()
    var forged = try handshake.accept(try sessions.open(handshake.hello, as: scene.identity, from: .direct)).1
    forged[forged.count - 1] ^= 0x01
    #expect(throws: SessionRefusal.self, "\(ending)") { try sessions.receive(forged, from: .direct) }
    let counted = sessions.metrics.series(MetricCatalog.handshakesTotal)
    // The eviction's hello is held pending, and counted at its own end.
    #expect(counted == [["result": "unfinished"]: 1], "\(ending)")
  }
}

/// A frame of no session held is counted, whether only its header was screened or the whole frame taken.
@Test(.timeLimit(.minutes(1))) func framesOfNoSessionHeldAreCounted() throws {
  let scene = try SessionScene()
  let sessions = store(scene, log: CapturedLog())
  let other = try openSession(store(scene, log: CapturedLog()), scene)
  let frame = try other.seal(SessionRequest(method: "GET", path: "/jobs"))
  #expect(throws: SessionRefusal.unknown) {
    try sessions.screen(Data(frame.prefix(Frame.headerCount)), from: .direct)
  }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(frame, from: .direct) }
  #expect(throws: SessionRefusal.frame(.malformed)) { try sessions.screen(Data([0, 1]), from: .direct) }
  #expect(
    sessions.metrics.series(MetricCatalog.envelopeRejectsTotal) == [
      ["reason": "session_unknown"]: 2, ["reason": "malformed_frame"]: 1,
    ])
  // A frame of a session held passes.
  let held = try openSession(sessions, scene)
  try sessions.screen(try held.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
}

/// Refusals anyone can cause, before a signature verifies, are logged once per reason per refusal window, with the
/// number not logged since; each is still counted.
@Test(.timeLimit(.minutes(1))) func refusalsBeforeASignatureVerifiesAreLoggedOncePerWindow() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  for _ in 0..<5 {
    #expect(throws: SessionRefusal.self) {
      try sessions.open(Data("hello".utf8), as: scene.identity, from: .direct)
    }
  }
  #expect(log.lines("session_refused").map { $0["suppressed"]?.description } == ["0"])
  scene.clock.advance(by: 60)
  #expect(throws: SessionRefusal.self) {
    try sessions.open(Data("hello".utf8), as: scene.identity, from: .direct)
  }
  #expect(log.lines("session_refused").map { $0["suppressed"]?.description } == ["0", "4"])
  #expect(sessions.metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "malformed"]) == 6)

  // A replayed hello verified its signature first, and its session is held: logged once, with its signer.
  let handshake = try scene.initiator()
  _ = try sessions.open(handshake.hello, as: scene.identity, from: .direct)
  for _ in 0..<3 {
    #expect(throws: SessionRefusal.self) {
      try sessions.open(handshake.hello, as: scene.identity, from: .direct)
    }
  }
  let replayed = log.lines("session_refused").filter { $0["reason"]?.description == "replayed" }
  #expect(replayed.map { $0["peer"]?.description } == [Fleet.laptop])
  #expect(replayed.first?["suppressed"] == nil)
}

/// Sends `hello` to `sessions` `count` times, each refused.
private func resend(
  _ hello: Data, to sessions: SessionStore, as identity: SessionIdentity, times count: Int = 1
) {
  for _ in 0..<count {
    #expect(throws: SessionRefusal.self) { try sessions.open(hello, as: identity, from: .direct) }
  }
}

/// A captured hello verifies every time it is sent again, so anyone who saw it can make the coordinator refuse it
/// after its signatures as often as they like: the copies of one hello are logged once per window, each counted.
@Test(.timeLimit(.minutes(1))) func copiesOfOneHelloAreLoggedOncePerWindow() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let replay = InMemoryReplayStore()
  let handshake = try scene.initiator()
  _ = try store(scene, log: log, replayStore: replay).open(handshake.hello, as: scene.identity, from: .direct)
  // A store that holds no session of this hello, as after its session ended.
  let sessions = store(scene, log: log, replayStore: replay)
  resend(handshake.hello, to: sessions, as: scene.identity, times: 100)
  #expect(log.lines("session_refused").map { $0["suppressed"]?.description } == ["0"])
  #expect(log.lines("session_refused").first?["peer"]?.description == Fleet.laptop)
  #expect(sessions.metrics.value(MetricCatalog.replayRejectsTotal) == 100)
  #expect(sessions.metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "replayed"]) == 100)
  #expect(sessions.metrics.value(MetricCatalog.handshakesTotal, ["result": "refused"]) == 100)

  scene.clock.advance(by: 60)
  resend(handshake.hello, to: sessions, as: scene.identity)
  #expect(log.lines("session_refused").map { $0["suppressed"]?.description } == ["0", "99"])
}

/// The window is kept per signer and reason, so one signer's copies never hide another's, or another reason; a
/// window begun at a time a reset took the clock back from is over.
@Test(.timeLimit(.minutes(1))) func helloCopiesAreWindowedPerSignerAndReason() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let replay = InMemoryReplayStore()
  let laptop = try scene.initiator()
  let phone = try scene.initiator(as: Fleet.phone)
  // Refused for naming another responder before it is recorded, so each copy is refused for that again.
  let misaddressed = try scene.initiator()
  let first = store(scene, log: log, replayStore: replay)
  for hello in [laptop.hello, phone.hello] { _ = try first.open(hello, as: scene.identity, from: .direct) }
  let sessions = store(scene, log: log, replayStore: replay)
  let other = SessionIdentity(id: Fleet.mac, key: scene.fleet.key(Fleet.mac))
  for _ in 0..<3 {
    resend(laptop.hello, to: sessions, as: scene.identity)
    resend(phone.hello, to: sessions, as: scene.identity)
    resend(misaddressed.hello, to: sessions, as: other)
  }
  let lines = { log.lines("session_refused").map { [$0["peer"]?.description, $0["reason"]?.description] } }
  #expect(
    lines() == [
      [Fleet.laptop, "replayed"], [Fleet.phone, "replayed"], [Fleet.laptop, "responder_mismatch"],
    ])

  scene.clock.advance(by: -30)
  resend(laptop.hello, to: sessions, as: scene.identity)
  #expect(lines().count == 4)
  #expect(log.lines("session_refused").last?["suppressed"]?.description == "2")
}

/// Copies of a hello whose session is held are logged once while it is held, pending or open, however many windows
/// pass; each is counted. Once the session ends, its hello's copies are windowed like any other's.
@Test(.timeLimit(.minutes(1))) func copiesOfAHeldSessionsHelloAreLoggedOncePerSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let handshake = try scene.initiator()
  let (session, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  resend(handshake.hello, to: sessions, as: scene.identity, times: 3)
  guard case .opened = try sessions.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  scene.clock.advance(by: 60)
  resend(handshake.hello, to: sessions, as: scene.identity, times: 3)
  let lines = {
    log.lines("session_refused").map { [$0["peer"]?.description, $0["suppressed"]?.description] }
  }
  #expect(lines() == [[Fleet.laptop, nil]])
  #expect(sessions.metrics.value(MetricCatalog.replayRejectsTotal) == 6)

  guard case .closed = try sessions.receive(try #require(session.close()), from: .direct) else {
    throw SessionSceneError.unexpected("not closed")
  }
  resend(handshake.hello, to: sessions, as: scene.identity, times: 3)
  #expect(lines() == [[Fleet.laptop, nil], [Fleet.laptop, "0"]])
  #expect(sessions.metrics.value(MetricCatalog.replayRejectsTotal) == 9)
}

/// A copy refused while its session's finish is checked marks the pending session, and the open session it becomes
/// keeps the mark: the copies after it are not logged again.
@Test(.timeLimit(.minutes(1))) func aCopyRefusedWhileItsFinishIsCheckedIsLoggedOnce() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let copying = Mutex<(SessionStore, Data)?>(nil)
  let sessions = store(
    scene, log: log,
    interleaving: SessionStore.Interleaving(afterFinishOpened: {
      guard let (sessions, hello) = copying.withLock({ $0 }) else { return }
      _ = try? sessions.open(hello, as: scene.identity, from: .direct)
    }))
  let handshake = try scene.initiator()
  let (_, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  copying.withLock { $0 = (sessions, handshake.hello) }
  guard case .opened = try sessions.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  copying.withLock { $0 = nil }
  scene.clock.advance(by: 60)
  resend(handshake.hello, to: sessions, as: scene.identity, times: 2)
  #expect(log.lines("session_refused").count == 1)
  #expect(sessions.metrics.value(MetricCatalog.replayRejectsTotal) == 3)
}

/// A hello whose signature does not verify names nobody: the signer its header claims is not taken as its peer.
@Test(.timeLimit(.minutes(1))) func aHelloWhoseSignatureFailsNamesNoPeer() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  var forged = try scene.initiator().hello
  forged[forged.count - 1] ^= 1
  #expect(throws: SessionRefusal.handshake(.object(.invalidSignature))) {
    try sessions.open(forged, as: scene.identity, from: .direct)
  }
  let line = try #require(log.lines("session_refused").first)
  #expect(line["reason"]?.description == "invalid_signature")
  #expect(line["peer"] == nil)
}

/// Hellos whose headers name signers no roster lists are refused before any signature verifies, so however many
/// signers they name, they take no place among the (signer, reason) windows: a real signer's stays.
@Test(.timeLimit(.minutes(1))) func forgedSignersEndNoSignersWindow() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let replay = InMemoryReplayStore()
  let handshake = try scene.initiator()
  _ = try store(scene, log: log, replayStore: replay).open(handshake.hello, as: scene.identity, from: .direct)
  let sessions = store(scene, log: log, replayStore: replay)
  resend(handshake.hello, to: sessions, as: scene.identity)
  scene.clock.advance(by: 1)
  let key = scene.fleet.key(Fleet.laptop)
  let trust = try scene.current
  for index in 0...SessionAlarms.helloRefusalKeys {
    let forged = try SessionInitiator(
      identity: SessionIdentity(id: "forged-\(index)", key: key), responder: SessionScene.coordinatorID,
      roster: trust.roster, highestEpochSeen: trust.highestEpochSeen, clock: scene.clock)
    #expect(throws: SessionRefusal.handshake(.object(.unknownSigner))) {
      try sessions.open(forged.hello, as: scene.identity, from: .direct)
    }
  }
  resend(handshake.hello, to: sessions, as: scene.identity)
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["replayed", "unknown_signer"])
}

/// A key that signs nothing: the coordinator's, when its key store fails.
private struct UnusableKey: CompositeSigningKey {
  let publicKey: CompositePublicKey

  func signature(
    for message: some DataProtocol, context: some DataProtocol
  ) throws(CompositeSignatureError) -> Data {
    throw .invalidSignature
  }
}

/// A hello the coordinator fails to answer after recording it is logged every time, with its signer: a copy of it
/// is refused as `replayed`, so each refusal for this reason takes a new hello its signer made.
@Test(.timeLimit(.minutes(1))) func hellosRefusedOnceRecordedAreLoggedEveryTime() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let unusable = SessionIdentity(
    id: SessionScene.coordinatorID, key: UnusableKey(publicKey: scene.identity.key.publicKey))
  for _ in 0..<3 {
    #expect(throws: SessionRefusal.handshake(.signingFailed)) {
      try sessions.open(try scene.initiator().hello, as: unusable, from: .direct)
    }
  }
  #expect(
    log.lines("session_refused").map { [$0["reason"]?.description, $0["peer"]?.description] }
      == Array(repeating: ["signing_failed", Fleet.laptop], count: 3))
  #expect(log.lines("session_refused").allSatisfy { $0["suppressed"] == nil })
}

/// A finish that does not open is a frame anyone holding the session id can send: logged once per window.
@Test(.timeLimit(.minutes(1))) func refusedFinishesAreLoggedOncePerWindow() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  for _ in 0..<3 {
    let handshake = try scene.initiator()
    var (_, finish) = try handshake.accept(
      try sessions.open(handshake.hello, as: scene.identity, from: .direct))
    finish[finish.count - 1] ^= 1
    #expect(throws: SessionRefusal.self) { try sessions.receive(finish, from: .direct) }
  }
  let refused = log.lines("session_refused").filter { $0["reason"]?.description == "frame_unseal_failed" }
  #expect(refused.count == 1)
  #expect(refused.first?["peer"]?.description == Fleet.laptop)
}

/// A whole handshake copied after its replay records were pruned, as after a reset (docs/spec/time.md,
/// "Quarantine"): the hello is answered with a new accept, under new keys, and the copied finish was sealed under the
/// first handshake's, so no session opens.
@Test(.timeLimit(.minutes(1))) func aHandshakeCopiedOnceItsRecordsArePrunedOpensNoSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let handshake = try scene.initiator()
  let first = store(scene, log: log)
  let (_, finish) = try handshake.accept(try first.open(handshake.hello, as: scene.identity, from: .direct))
  guard case .opened = try first.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }

  let afterReset = store(scene, log: log)
  _ = try afterReset.open(handshake.hello, as: scene.identity, from: .direct)
  #expect(throws: SessionRefusal.handshake(.frame(.unsealFailed))) {
    try afterReset.receive(finish, from: .direct)
  }
  #expect(log.lines("session_opened").count == 1)
}

/// A monotonic clock a test moves.
private final class Elapsed: Sendable {
  private let now = Mutex(Duration.zero)
  @Sendable func read() -> Duration { now.withLock { $0 } }
  func advance(by duration: Duration) { now.withLock { $0 += duration } }
}

/// A session is held as the origin's its hello arrived on. A finish or a frame from another origin, the session's own
/// peer's included, finds no session: refused as `session_unknown` exactly as a frame naming no session is, counted
/// as one, and ending, sweeping or marking nothing. The session goes on on its own origin: its turn, its counters
/// and the time of its previous frame are as before, so the very frame refused is then taken there, and is no recent
/// frame once that time has passed.
@Test(.timeLimit(.minutes(1)), arguments: [RequestOrigin.direct, .relay])
func aFrameFromAnotherOriginFindsNoSessionAndMovesNothing(opened origin: RequestOrigin) throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let elapsed = Elapsed()
  let sessions = store(scene, log: log, elapsed: elapsed.read)
  let unknown = {
    sessions.metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "session_unknown"]) ?? 0
  }
  let elsewhere = other(than: origin)
  let handshake = try scene.initiator()
  let (session, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: origin))

  // The finish, from elsewhere, finds no pending session, as a finish of no session does.
  #expect(throws: SessionRefusal.unknown) { try sessions.screen(ofNoSession(finish), from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(ofNoSession(finish), from: elsewhere) }
  #expect(unknown() == 2)
  #expect(throws: SessionRefusal.unknown) { try sessions.screen(finish, from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(finish, from: elsewhere) }
  #expect(unknown() == 4)
  try sessions.screen(finish, from: origin)
  guard case .opened = try sessions.receive(finish, from: origin) else {
    throw SessionSceneError.unexpected("not opened")
  }

  // Past the freshness of the session's previous frame, the peer's next request, from elsewhere.
  let request = SessionRequest(method: "GET", path: "/jobs")
  let frame = try session.seal(request)
  elapsed.advance(by: JobObjects.heartbeatFreshness + .seconds(1))
  #expect(throws: SessionRefusal.unknown) { try sessions.screen(ofNoSession(frame), from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(ofNoSession(frame), from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.screen(frame, from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(frame, from: elsewhere) }
  #expect(unknown() == 8)
  #expect(sessions.activeCount == 1)
  #expect(log.lines("session_closed").isEmpty)
  #expect(log.lines("session_refused").isEmpty)

  // The same frame on the session's own origin: taken, and not recent, as nothing moved the time of the one before.
  try sessions.screen(frame, from: origin)
  guard case .request(let taken, let exchange) = try sessions.receive(frame, from: origin) else {
    throw SessionSceneError.unexpected("no request")
  }
  #expect(taken == request)
  #expect(exchange.origin == origin)
  #expect(!exchange.recent)
  let answer = try sessions.respond(
    SessionResponse(status: 200), to: exchange, fallback: SessionResponse(status: 500))
  #expect(try session.open(answer) == .response(SessionResponse(status: 200)))
  guard case .closed = try sessions.receive(try #require(session.close()), from: origin) else {
    throw SessionSceneError.unexpected("not closed")
  }
  let closed = try #require(log.lines("session_closed").first)
  #expect(closed["reason"]?.description == "peer_closed")
  #expect(closed["frames_in"]?.description == "3")
  #expect(closed["frames_out"]?.description == "1")
  #expect(unknown() == 8)

  // A session its own origin would find has to end, idle too long or pending past its wait: from elsewhere a frame of
  // it still finds no session, and ends none, so no close answers it and nothing shows the session was held.
  let settings = SessionSettings()
  let idleHandshake = try scene.initiator()
  let (idle, idleFinish) = try idleHandshake.accept(
    try sessions.open(idleHandshake.hello, as: scene.identity, from: origin))
  guard case .opened = try sessions.receive(idleFinish, from: origin) else {
    throw SessionSceneError.unexpected("not opened")
  }
  let pendingHandshake = try scene.initiator()
  let (_, pendingFinish) = try pendingHandshake.accept(
    try sessions.open(pendingHandshake.hello, as: scene.identity, from: origin))
  scene.clock.advance(by: TimeInterval(max(settings.idleSeconds, settings.pendingSeconds) + 1))
  let idleFrame = try idle.seal(request)
  let ended = log.lines("session_closed").count
  let active = sessions.activeCount
  #expect(throws: SessionRefusal.unknown) { try sessions.screen(idleFrame, from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(idleFrame, from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.screen(pendingFinish, from: elsewhere) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(pendingFinish, from: elsewhere) }
  #expect(sessions.activeCount == active)
  #expect(log.lines("session_closed").count == ended)
  // Their own origin finds each, and ends it: both were held all along.
  guard case .ending = try sessions.receive(idleFrame, from: origin) else {
    throw SessionSceneError.unexpected("not ended")
  }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(pendingFinish, from: origin) }
  #expect(
    log.lines("session_closed").dropFirst(ended).map { $0["reason"]?.description } == [
      "idle", "pending_expired",
    ])
}

/// A frame is evidence that its peer was alive only when it is recent and the direct listener took its session: a
/// relayed session's frames never are, recent or not.
@Test(.timeLimit(.minutes(1))) func onlyARecentFrameOfADirectSessionIsLivenessEvidence() throws {
  let scene = try SessionScene()
  let elapsed = Elapsed()
  let sessions = store(scene, log: CapturedLog(), elapsed: elapsed.read)
  func evidence(from origin: RequestOrigin, after wait: Duration) throws -> (recent: Bool, evidence: String?)
  {
    let handshake = try scene.initiator()
    let (session, finish) = try handshake.accept(
      try sessions.open(handshake.hello, as: scene.identity, from: origin))
    _ = try sessions.receive(finish, from: origin)
    elapsed.advance(by: wait)
    guard
      case .request(_, let exchange) = try sessions.receive(
        try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: origin)
    else { throw SessionSceneError.unexpected("no request") }
    _ = try sessions.respond(
      SessionResponse(status: 200), to: exchange, fallback: SessionResponse(status: 500))
    return (exchange.recent, exchange.livenessEvidence)
  }
  let fresh = JobObjects.heartbeatFreshness
  #expect(try evidence(from: .direct, after: fresh) == (true, Fleet.laptop))
  #expect(try evidence(from: .direct, after: fresh + .seconds(1)) == (false, nil))
  #expect(try evidence(from: .relay, after: fresh) == (true, nil))
  #expect(try evidence(from: .relay, after: fresh + .seconds(1)) == (false, nil))
}
