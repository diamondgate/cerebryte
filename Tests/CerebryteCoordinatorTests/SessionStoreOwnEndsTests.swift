import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteSession
@testable import CerebryteSessionServer

// What the session table gives whatever carries its own sessions over a link: each end of one as it ends, the id of
// the session a hello opened, whether a session is still held, and its end when the link has to end it.

/// What the store was given of its own sessions' ends.
private final class EndsSeen: Sendable {
  private let held = Mutex<[OwnEnd]>([])
  var all: [OwnEnd] { held.withLock { $0 } }
  func record(_ ends: [OwnEnd]) { held.withLock { $0 += ends } }
}

private func store(
  _ scene: SessionScene, log: CapturedLog, ends: EndsSeen, routed: RoutedEndsSeen = RoutedEndsSeen()
) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  return SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: logger, frameFreshness: JobObjects.heartbeatFreshness,
    routedEnded: routed.record, ownEnded: ends.record)
}

/// What the store gave its routed sessions' links.
private final class RoutedEndsSeen: Sendable {
  private let held = Mutex<[RoutedEnd]>([])
  var all: [RoutedEnd] { held.withLock { $0 } }
  func record(_ ends: [RoutedEnd]) { held.withLock { $0 += ends } }
}

/// A whole handshake by the laptop: the client's open session.
private func opened(_ store: SessionStore, _ scene: SessionScene) throws -> InitiatorSession {
  let handshake = try scene.initiator()
  let (session, finish) = try handshake.accept(
    try store.open(handshake.hello, as: scene.identity, from: .direct))
  guard case .opened = try store.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  return session
}

@Test(.timeLimit(.minutes(1))) func everyEndOfTheStoresOwnSessionsIsToldAsItEnds() throws {
  let scene = try SessionScene()
  let ends = EndsSeen()
  let sessions = store(scene, log: CapturedLog(), ends: ends)
  let closing = try opened(sessions, scene)
  guard case .closed = try sessions.receive(try #require(closing.close()), from: .direct) else {
    throw SessionSceneError.unexpected("not closed")
  }
  #expect(ends.all == [OwnEnd(sessionID: closing.sessionID, reason: .peerClosed)])

  let pending = try scene.initiator()
  _ = try sessions.open(pending.hello, as: scene.identity, from: .direct)
  let open = try opened(sessions, scene)
  scene.clock.advance(by: TimeInterval(SessionSettings().pendingSeconds + 1))
  sessions.sweep()
  #expect(ends.all.last == OwnEnd(sessionID: pending.sessionID, reason: .pendingExpired))
  sessions.closeAll(.shutdown)
  #expect(ends.all.last == OwnEnd(sessionID: open.sessionID, reason: .shutdown))
  #expect(ends.all.count == 3)
}

/// The session a frame ends as it arrives is told before the frame is answered: the call that ended it returns after.
@Test(.timeLimit(.minutes(1))) func aSessionAFrameEndsIsToldBeforeTheFrameIsAnswered() throws {
  let scene = try SessionScene()
  let ends = EndsSeen()
  let sessions = store(scene, log: CapturedLog(), ends: ends)
  let session = try opened(sessions, scene)
  scene.clock.advance(by: TimeInterval(SessionSettings().idleSeconds + 1))
  guard
    case .ending = try sessions.receive(
      try session.seal(SessionRequest(method: "GET", path: "/")), from: .direct)
  else {
    throw SessionSceneError.unexpected("not ended")
  }
  #expect(ends.all == [OwnEnd(sessionID: session.sessionID, reason: .idle)])
}

@Test(.timeLimit(.minutes(1))) func openingAHelloAnswersTheIdOfTheSessionHeldForIt() throws {
  let scene = try SessionScene()
  let sessions = store(scene, log: CapturedLog(), ends: EndsSeen())
  let handshake = try scene.initiator()
  #expect(!sessions.holds(handshake.sessionID))
  let (id, accept) = try sessions.openSession(handshake.hello, as: scene.identity, from: .relay)
  #expect(id == handshake.sessionID)
  #expect(sessions.holds(id))
  let (session, finish) = try handshake.accept(accept)
  #expect(session.sessionID == id)
  _ = try sessions.receive(finish, from: .relay)
  #expect(sessions.holds(id))
}

/// A link's end of a session ends it once, open or pending, logged with the listener's reason when it gave one, and
/// told as any other end; a frame of it then finds no session.
@Test(.timeLimit(.minutes(1))) func aLinksEndOfASessionEndsItOnce() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let ends = EndsSeen()
  let sessions = store(scene, log: log, ends: ends)
  let session = try opened(sessions, scene)
  #expect(sessions.end(session.sessionID, .listenerEnded, listenerReason: "answer_lost"))
  #expect(!sessions.end(session.sessionID, .listenerEnded, listenerReason: "answer_lost"))
  #expect(!sessions.holds(session.sessionID))
  #expect(throws: SessionRefusal.unknown) {
    try sessions.receive(try session.seal(SessionRequest(method: "GET", path: "/")), from: .direct)
  }
  let closed = try #require(log.lines("session_closed").first)
  #expect(closed["reason"]?.description == "listener_ended")
  #expect(closed["listener_reason"]?.description == "answer_lost")

  let pending = try scene.initiator()
  _ = try sessions.open(pending.hello, as: scene.identity, from: .direct)
  #expect(sessions.end(pending.sessionID, .linkClosed))
  let dropped = try #require(log.lines("session_closed").last)
  #expect(dropped["reason"]?.description == "link_closed")
  #expect(dropped["listener_reason"] == nil)
  #expect(
    ends.all == [
      OwnEnd(sessionID: session.sessionID, reason: .listenerEnded),
      OwnEnd(sessionID: pending.sessionID, reason: .linkClosed),
    ])
}

/// A routed session is the coordinator's to forward, not one of its own: its end goes to its link alone, and a link's
/// end of one of the store's own sessions never ends it.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionIsNeverToldOrEndedAsOneOfTheStoresOwn() throws {
  let scene = try SessionScene()
  let responder = Fleet.linux
  try scene.adopt { document in
    document.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
    for index in document.identities.indices where document.identities[index].id == responder {
      document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
    }
  }
  let ends = EndsSeen()
  let routedEnds = RoutedEndsSeen()
  let sessions = store(scene, log: CapturedLog(), ends: ends, routed: routedEnds)
  let trust = try scene.current
  let initiator = try SessionInitiator(
    identity: SessionIdentity(id: Fleet.laptop, key: scene.fleet.key(Fleet.laptop)), responder: responder,
    service: .model, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen, clock: scene.clock)
  let hello = try sessions.openRouted(initiator.hello, as: SessionScene.coordinatorID, from: .direct)
  #expect(!sessions.holds(hello.sessionID))
  #expect(!sessions.end(hello.sessionID, .linkClosed))
  #expect(routedEnds.all.isEmpty)
  sessions.closeAll(.shutdown)
  #expect(routedEnds.all.map(\.sessionID) == [hello.sessionID])
  #expect(ends.all.isEmpty)
}
