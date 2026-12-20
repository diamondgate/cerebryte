import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@testable import CerebryteCoordinator

// The coordinator's sessions (docs/spec/session.md, "Ending"; docs/operations.md, "Sessions"): limits, and every way
// a session ends, each logged with its reason.

private func store(
  _ scene: SessionScene, _ settings: SessionSettings = SessionSettings(), log: CapturedLog,
  replayStore: any ReplayStore = InMemoryReplayStore()
) -> SessionStore {
  let roster = scene.roster
  return SessionStore(
    settings: settings, clock: scene.clock, roster: { roster.current }, replayStore: replayStore,
    logger: Logger(label: "test") { _ in log })
}

/// A whole handshake by `id` through `store`: the client's open session.
private func openSession(
  _ store: SessionStore, _ scene: SessionScene, as id: String = Fleet.laptop
) throws -> InitiatorSession {
  let handshake = try scene.initiator(as: id)
  let (session, finish) = try handshake.accept(try store.open(handshake.hello, as: scene.identity))
  guard case .opened = try store.receive(finish) else { throw SessionSceneError.unexpected("not opened") }
  return session
}

/// One exchange of a read, answered `status` by the store: what the client opened.
private func exchange(_ store: SessionStore, _ session: InitiatorSession) throws -> InitiatorEvent {
  switch try store.receive(try session.seal(SessionRequest(method: "GET", path: "/jobs"))) {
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

  guard case .closed = try sessions.receive(try #require(session.close())) else {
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
  _ = try store(scene, log: log, replayStore: replay).open(handshake.hello, as: scene.identity)
  for sessions in [store(scene, log: log, replayStore: replay), store(scene, log: log, replayStore: replay)] {
    #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
      try sessions.open(handshake.hello, as: scene.identity)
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
    try store(scene, log: log).open(handshake.hello, as: other)
  }
  #expect(log.lines("session_refused").first?["reason"]?.description == "responder_mismatch")
  #expect(log.lines("session_refused").first?["peer"] == nil)
}

@Test(.timeLimit(.minutes(1))) func withoutARosterNoSessionOpens() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = SessionStore(
    settings: SessionSettings(), clock: scene.clock, roster: { nil }, replayStore: InMemoryReplayStore(),
    logger: Logger(label: "test") { _ in log })
  #expect(throws: SessionRefusal.rosterUnavailable) {
    try sessions.open(try scene.initiator().hello, as: scene.identity)
  }
}

/// A finish that does not verify is refused, under the peer, and its pending session is gone.
@Test(.timeLimit(.minutes(1))) func aRefusedFinishEndsItsPendingSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let handshake = try scene.initiator()
  let (_, finish) = try handshake.accept(try sessions.open(handshake.hello, as: scene.identity))
  var altered = finish
  altered[altered.count - 1] ^= 1
  #expect(throws: SessionRefusal.handshake(.frame(.unsealFailed))) { try sessions.receive(altered) }
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(finish) }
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
  #expect(throws: SessionRefusal.unknown) { try store(scene, log: log).receive(frame) }
  #expect(throws: SessionRefusal.frame(.malformed)) { try other.receive(Data([0, 1])) }
}

// MARK: Lifetimes

/// A pending session waits for its finish as long as the setting says, through that second, and no longer.
@Test(.timeLimit(.minutes(1))) func aPendingSessionWaitsForItsFinishThroughItsLimit() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let onTime = try scene.initiator()
  let late = try scene.initiator()
  let (_, onTimeFinish) = try onTime.accept(try sessions.open(onTime.hello, as: scene.identity))
  let (_, lateFinish) = try late.accept(try sessions.open(late.hello, as: scene.identity))
  scene.clock.advance(by: 30)
  guard case .opened = try sessions.receive(onTimeFinish) else { throw SessionSceneError.unexpected("") }
  scene.clock.advance(by: 1)
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(lateFinish) }
  #expect(log.closeReasons == ["pending_expired"])
}

@Test(.timeLimit(.minutes(1))) func aSweepEndsAPendingSessionPastItsLimit() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.pendingSeconds = 5
  let sessions = store(scene, settings, log: log)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity)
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
    try sessions.receive(try idle.seal(SessionRequest(method: "GET", path: "/")))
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
    try sessions.receive(try atSweep.seal(SessionRequest(method: "GET", path: "/jobs")))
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
      document.identities[index].labels.append("studio")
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
  let (_, finish) = try pending.accept(try sessions.open(pending.hello, as: scene.identity))
  try scene.adopt { $0.epoch += 1 }
  #expect(try exchange(sessions, session) == .closed)
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(finish) }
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

/// A frame that does not open ends its session, which then knows nothing more.
@Test(.timeLimit(.minutes(1))) func aRefusedFrameEndsTheSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let session = try openSession(sessions, scene)
  var frame = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  frame[frame.count - 1] ^= 1
  #expect(throws: SessionRefusal.frame(.unsealFailed)) { try sessions.receive(frame) }
  #expect(log.closeReasons == ["frame_rejected"])
  frame[frame.count - 1] ^= 1
  #expect(throws: SessionRefusal.unknown) { try sessions.receive(frame) }
}

/// A response too large for a frame is answered with the fallback instead, and the session goes on.
@Test(.timeLimit(.minutes(1))) func aResponseTooLargeForAFrameIsAnsweredWithTheFallback() throws {
  let scene = try SessionScene()
  let sessions = store(scene, log: CapturedLog())
  let session = try openSession(sessions, scene)
  guard
    case .request(_, let inFlight) = try sessions.receive(
      try session.seal(SessionRequest(method: "GET", path: "/")))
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
    try sessions.receive(try oldest.seal(SessionRequest(method: "GET", path: "/jobs")))
  }
  #expect(try exchange(sessions, used) == .response(SessionResponse(status: 200)))
  // Another identity is not held to the laptop's limit.
  _ = try openSession(sessions, scene, as: Fleet.agent)
  _ = try openSession(sessions, scene, as: Fleet.agent)
  #expect(log.closeReasons == ["evicted"])
}

/// No more sessions are held than the total limit, pending ones included, nor more pending than their own limit.
@Test(.timeLimit(.minutes(1))) func helloesBeyondTheTotalOrPendingLimitAreRefused() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.perIdentity = 16
  settings.total = 16
  settings.pending = 8
  let sessions = store(scene, settings, log: log)
  for _ in 0..<8 { _ = try openSession(sessions, scene) }
  for _ in 0..<8 { _ = try sessions.open(try scene.initiator(as: Fleet.agent).hello, as: scene.identity) }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator(as: Fleet.otherAgent).hello, as: scene.identity)
  }
  // Once the pending ones lapse, there is room again, though not for more than eight pending.
  scene.clock.advance(by: 31)
  for _ in 0..<8 {
    _ = try sessions.open(try scene.initiator(as: Fleet.otherAgent).hello, as: scene.identity)
  }
  #expect(throws: SessionRefusal.capacity) {
    try sessions.open(try scene.initiator(as: Fleet.phone).hello, as: scene.identity)
  }
  let refused = log.lines("session_refused").map { $0["reason"]?.description }
  #expect(refused == ["capacity", "capacity"])
  #expect(log.lines("session_refused").last?["peer"]?.description == Fleet.phone)
}

/// A stop ends every session, each logged.
@Test(.timeLimit(.minutes(1))) func closingAllEndsEverySession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let sessions = store(scene, log: log)
  let open = try openSession(sessions, scene)
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity)
  sessions.closeAll(.shutdown)
  #expect(log.closeReasons == ["shutdown", "shutdown"])
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try open.seal(SessionRequest(method: "GET", path: "/jobs")))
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
