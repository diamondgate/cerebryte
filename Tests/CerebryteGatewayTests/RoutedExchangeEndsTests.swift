import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// The ends of the gateway's routed sessions on its link (docs/spec/link.md, "`ended`", "Link drops"): what it tells
// the coordinator, and when, and what it does with the coordinator's.

/// Each end of the gateway's table is told as the link names it, or not told at all: never as a reason only the
/// coordinator sends, which the coordinator would close the link for.
@Test(.timeLimit(.minutes(1))) func eachEndOfTheTableIsToldAsTheLinkNamesItOrNotAtAll() {
  let expected: [SessionCloseReason: LinkEndReason?] = [
    .peerClosed: .peerClosed, .idle: .idle, .maximumAge: .aged, .rosterEntryChanged: .rosterChanged,
    .epochChanged: .rosterChanged, .responderNotServing: .rosterChanged, .frameRejected: .frameRejected,
    .frameLimit: .frameLimit, .sealingFailed: .closed, .exchangeAbandoned: .closed, .evicted: nil,
    .shutdown: nil, .pendingExpired: nil, .linkClosed: nil, .listenerEnded: nil, .clockReset: nil,
    .answerLost: nil, .responderEnded: nil,
  ]
  #expect(Set(expected.keys) == Set(SessionCloseReason.allCases))
  for (reason, told) in expected {
    #expect(RoutedExchanges.endReason(for: reason) == told, "\(reason)")
    if let told { #expect(LinkEndReason.mayBeSent(told.rawValue, by: .dialer), "\(reason)") }
  }
}

/// The settings with the shortest idle limit, so a session idles out within a short move of the clock.
private var shortIdle: GatewaySettings {
  var settings = GatewaySettings()
  settings.sessions.idleSeconds = 60
  return settings
}

/// A frame of a session past its idle limit is answered with the gateway's close, and the `ended` follows that
/// answer, written only once the answer is written whole.
@Test(.timeLimit(.minutes(1))) func theAnswerGoesBeforeTheEnded() async throws {
  let link = try LinkScene(try GatewayScene(), settings: shortIdle)
  let (session, helloID) = try await link.opened()
  link.scene.clock.advance(by: TimeInterval(shortIdle.sessions.idleSeconds + 1))
  link.harness.hold()
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  let answer = try await link.harness.reply(to: id)
  #expect(answer.status == 200)
  #expect(try session.open(answer.body) == .closed)
  #expect(link.harness.ends.isEmpty)
  link.harness.release()
  try await eventually { !link.harness.ends.isEmpty }
  let ended = LinkMessage.ended(requestID: helloID, sessionID: session.sessionID.bytes, reason: "idle")
  #expect(link.harness.messages.suffix(2) == [.answer(requestID: id, answer), ended])
}

/// A session that ends while its accept is written and not yet sent is told after its accept, which is in flight
/// under it.
@Test(.timeLimit(.minutes(1))) func anEndedFollowsTheAcceptOfItsSession() async throws {
  let link = try LinkScene(try GatewayScene())
  let initiator = try link.initiator()
  link.harness.hold()
  let (helloID, accept) = try await link.hello(initiator)
  #expect(accept.status == 200)
  #expect(link.store.end(initiator.sessionID, .rosterEntryChanged))
  #expect(link.harness.ends.isEmpty)
  link.harness.release()
  try await eventually { !link.harness.ends.isEmpty }
  #expect(
    link.harness.messages.last
      == .ended(requestID: helloID, sessionID: initiator.sessionID.bytes, reason: "roster_changed"))
}

/// A link that ends with an accept written and not yet sent owed it: the session the accept was for ends.
@Test(.timeLimit(.minutes(1))) func aLinkThatEndsBeforeAnAcceptIsSentEndsItsSession() async throws {
  let link = try LinkScene(try GatewayScene())
  let initiator = try link.initiator()
  link.harness.hold()
  #expect(try await link.hello(initiator).reply.status == 200)
  #expect(link.link.end() == 1)
  #expect(!link.store.holds(initiator.sessionID))
}

/// With a request and a close of one session in flight, its `ended` follows both answers.
@Test(.timeLimit(.minutes(1))) func theEndedFollowsEveryAnswerOfItsSessionInFlight() async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, helloID) = try await link.opened()
  link.harness.hold()
  _ = try await link.frame(try session.seal(LinkScene.request))
  #expect(try await link.frame(try #require(session.close())) == LinkReply(status: 204, body: Data()))
  link.harness.releaseOne()
  #expect(link.harness.ends.isEmpty)
  link.harness.releaseOne()
  try await eventually { !link.harness.ends.isEmpty }
  #expect(
    link.harness.ends == [
      .ended(requestID: helloID, sessionID: session.sessionID.bytes, reason: "peer_closed")
    ])
  link.harness.release()
}

/// An `ended` of a reason only the gateway sends breaks the link's rules, `1002`, and ends nothing.
@Test(.timeLimit(.minutes(1)), arguments: ["peer_closed", "closed", "frame_rejected", "frame_limit"])
func anEndedOfTheGatewaysOwnReasonIsAProtocolError(reason: String) async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, _) = try await link.opened()
  #expect(link.link.ended(sessionID: session.sessionID.bytes, reason: reason) == .close(.protocolError))
  #expect(link.store.holds(session.sessionID))
}

/// An `ended` for a session the gateway does not hold, of any reason the coordinator may send or one the gateway does
/// not know, is counted and nothing else: nothing is written or closed, and the link goes on.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["idle", "aged", "roster_changed", "evicted", "clock_reset", "answer_lost", "a_later_reason"])
func anEndedForASessionNotHeldIsCountedAndNothingElse(reason: String) async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, _) = try await link.opened()
  let before = link.harness.messages
  let other = Data(repeating: 7, count: LinkMessage.sessionIDCount)
  #expect(link.link.ended(sessionID: other, reason: reason) == .unknownSession)
  #expect(link.harness.messages == before)
  #expect(try await link.frame(try session.seal(LinkScene.request)).status == 200)
}

/// The coordinator's `ended` ends the gateway's copy, logged `listener_ended` with its reason, and nothing is told
/// back; a frame of it then finds no session.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsEndedEndsTheGatewaysCopy() async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, _) = try await link.opened()
  #expect(link.link.ended(sessionID: session.sessionID.bytes, reason: "roster_changed") == .ended)
  #expect(!link.store.holds(session.sessionID))
  #expect(!link.exchanges.isAccepted(session.sessionID))
  let closed = try #require(link.scene.log.entries("session_closed").last)
  #expect(closed.metadata["reason"] == "listener_ended")
  #expect(closed.metadata["listener_reason"] == "roster_changed")
  #expect(try await link.frame(try session.seal(LinkScene.request)).status == 401)
  #expect(link.harness.ends.isEmpty)
  #expect(link.link.ended(sessionID: session.sessionID.bytes, reason: "roster_changed") == .unknownSession)
}

/// A pending session whose finish the table refuses ends without being told, and is let go: however many hellos are
/// accepted and finished badly, none is held here, and no `ended` is written.
@Test(.timeLimit(.minutes(1))) func aSessionWhoseFinishIsRefusedIsLetGo() async throws {
  let link = try LinkScene(try GatewayScene())
  var refused: [SessionID] = []
  for _ in 0..<8 {
    let initiator = try link.initiator()
    let (_, accept) = try await link.hello(initiator)
    #expect(accept.status == 200)
    #expect(link.exchanges.isAccepted(initiator.sessionID))
    var finish = try initiator.accept(accept.body).finish
    finish[finish.index(before: finish.endIndex)] ^= 1
    let answer = try await link.frame(finish)
    #expect((400..<500).contains(answer.status))
    #expect(!link.store.holds(initiator.sessionID))
    refused.append(initiator.sessionID)
  }
  #expect(refused.allSatisfy { !link.exchanges.isAccepted($0) })
  #expect(link.harness.ends.isEmpty)
}

/// The coordinator's `ended` for a session with a frame in flight, as for one whose answer it stopped waiting for,
/// frees the frame's place, and the answer is not written.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsEndedFreesThePlaceOfAFrameInFlight() async throws {
  let ending = Mutex<(link: RoutedExchanges.Link, session: SessionID)?>(nil)
  let outcome = Mutex<RoutedRead?>(nil)
  var settings = GatewaySettings()
  settings.linkExchangesInFlight = GatewaySettings.linkExchangesInFlightRange.lowerBound
  let link = try LinkScene(
    try GatewayScene(), settings: settings,
    sessionInterleaving: GatewaySessions.Interleaving(afterRequestJudged: {
      guard let (link, session) = ending.withLock({ $0.take() }) else { return }
      outcome.withLock { $0 = link.ended(sessionID: session.bytes, reason: "answer_lost") }
    }))
  let (session, _) = try await link.opened()
  ending.withLock { $0 = (link.link, session.sessionID) }
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  try await eventually { outcome.withLock { $0 } != nil }
  #expect(outcome.withLock { $0 } == .ended)
  // Every place is free for others: the frame's no longer counts, held back or not.
  link.harness.hold()
  for _ in 0..<settings.linkExchangesInFlight {
    let filler = link.nextRequestID()
    #expect(link.link.frame(requestID: filler, Data([0, 1])) == .taken)
    _ = try await link.harness.reply(to: filler)
  }
  #expect(link.harness.index(ofReplyTo: id) == nil)
  #expect(link.harness.ends.isEmpty)
}

/// The coordinator's `ended` for a session the table ended first, while a frame of it was in flight, is counted as one
/// for a session not held, and still frees the frame's place and drops the end the table told: neither the frame's
/// answer nor that end is written.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsEndedAfterTheTablesFreesThePlaceAndTheEnd() async throws {
  let ending = Mutex<(link: RoutedExchanges.Link, store: SessionStore, session: SessionID)?>(nil)
  let outcome = Mutex<RoutedRead?>(nil)
  var settings = GatewaySettings()
  settings.linkExchangesInFlight = GatewaySettings.linkExchangesInFlightRange.lowerBound
  let link = try LinkScene(
    try GatewayScene(), settings: settings,
    sessionInterleaving: GatewaySessions.Interleaving(afterRequestJudged: {
      guard let (link, store, session) = ending.withLock({ $0.take() }) else { return }
      store.end(session, .rosterEntryChanged)
      outcome.withLock { $0 = link.ended(sessionID: session.bytes, reason: "roster_changed") }
    }))
  let (session, _) = try await link.opened()
  ending.withLock { $0 = (link.link, link.store, session.sessionID) }
  link.harness.hold()
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  try await eventually { outcome.withLock { $0 } != nil }
  #expect(outcome.withLock { $0 } == .unknownSession)
  for _ in 0..<settings.linkExchangesInFlight {
    let filler = link.nextRequestID()
    #expect(link.link.frame(requestID: filler, Data([0, 1])) == .taken)
    _ = try await link.harness.reply(to: filler)
  }
  link.harness.release()
  // A later frame of the session is answered and frees nothing held for it.
  let closeID = link.nextRequestID()
  #expect(link.link.frame(requestID: closeID, try #require(session.close())) == .taken)
  #expect(try await link.harness.reply(to: closeID).status == 401)
  #expect(link.harness.index(ofReplyTo: id) == nil)
  #expect(link.harness.ends.isEmpty)
}

/// The sessions outlive their link: an end told over the next link carries the request id of the hello that opened
/// the session on the one before.
@Test(.timeLimit(.minutes(1))) func anEndOverTheNextLinkCarriesTheHellosRequestId() async throws {
  let link = try LinkScene(try GatewayScene(), settings: shortIdle)
  let (session, helloID) = try await link.opened()
  link.link.end()
  let next = LinkHarness()
  _ = link.exchanges.open(next)
  link.scene.clock.advance(by: TimeInterval(shortIdle.sessions.idleSeconds + 1))
  link.gateway.sessions.sweep()
  #expect(next.ends == [.ended(requestID: helloID, sessionID: session.sessionID.bytes, reason: "idle")])
  #expect(link.harness.ends.isEmpty)
}

/// The gateway tells nothing of a session its own limit evicts, which only the coordinator names, of a pending
/// session's wait, or of its stop.
@Test(.timeLimit(.minutes(1))) func evictionsPendingWaitsAndTheStopAreNotTold() async throws {
  var settings = GatewaySettings()
  // The fewest sessions_per_identity allows.
  settings.sessions.perIdentity = 2
  let link = try LinkScene(try GatewayScene(), settings: settings)
  var opened: [SessionID] = []
  for _ in 0...settings.sessions.perIdentity { opened.append(try await link.opened().session.sessionID) }
  // Open sessions alike in age are told apart by their random ids, so which one is evicted is not known.
  #expect(opened.count { !link.store.holds($0) } == 1)
  let pending = try link.initiator(as: Fleet.laptop)
  #expect(try await link.hello(pending).reply.status == 200)
  link.scene.clock.advance(by: TimeInterval(SessionSettings().pendingSeconds + 1))
  link.gateway.sessions.sweep()
  #expect(!link.store.holds(pending.sessionID))
  link.gateway.sessions.closeAll()
  for id in opened { #expect(!link.store.holds(id)) }
  #expect(link.harness.ends.isEmpty)
}

/// The standing's observer is told each change of the standing once, as it is judged, with the standing's lock let
/// go: it may call back into the sessions, and reads the standing it was told.
@Test(.timeLimit(.minutes(1))) func theStandingsObserverIsToldEachChange() throws {
  let scene = try GatewayScene()
  let worker = try scene.changingGateway(of: scene.roster) {
    $0.bindings.append(GatewayScene.binding("worker"))
  }
  let gateway = try scene.gateway(on: try scene.enrolled())
  let sessions = gateway.sessions
  let told = Mutex<[GatewayStanding]>([])
  sessions.observeStanding { standing, sequence in
    sessions.sweep()
    #expect(sessions.standingJudged == (standing, sequence))
    told.withLock { $0.append(standing) }
  }
  gateway.sessions.sweep()
  #expect(told.withLock { $0 }.isEmpty)
  _ = try gateway.roster.receive(
    DeliveredRosters(
      rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: worker)))
  gateway.sessions.sweep()
  let changes = told.withLock { $0 }
  #expect(changes.count == 1)
  #expect(changes.first != .serving)
}

/// A change away from serving is told only once each session it ends was told to the link, so the link's close,
/// which the change brings, never goes before them: judged at a sweep, or at a request, whose own session's end
/// follows its answer, and is told then.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func leavingServingIsToldOnceTheSessionsEndsAreTold(byARequest: Bool) async throws {
  let scene = try GatewayScene()
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 30)]
  }
  let link = try LinkScene(scene, chain: [scene.fleet.roster, scene.roster, expiring])
  let (session, _) = try await link.opened()
  _ = try await link.opened(as: Fleet.laptop)
  let told = Mutex<[(GatewayStanding, Int)]>([])
  let harness = link.harness
  link.gateway.sessions.observeStanding { standing, _ in
    told.withLock { $0.append((standing, harness.ends.count)) }
  }
  scene.clock.advance(by: 60)
  if byARequest {
    #expect(try await link.frame(try session.seal(LinkScene.request)).status == 200)
  } else {
    link.gateway.sessions.sweep()
  }
  try await eventually { told.withLock { !$0.isEmpty } }
  let changes = told.withLock { $0 }
  #expect(changes.count == 1)
  #expect(changes.first?.0 != .serving)
  #expect(changes.first?.1 == 2)
}

/// A change away from serving judged as a request is answered is told only once that answer is written, and its
/// session's `ended` after it; and, when the answer is not written, as on a link that ended, once it is not.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func leavingServingAtARequestIsToldOnceItsAnswerIsWritten(written: Bool) async throws {
  let scene = try GatewayScene()
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 30)]
  }
  let link = try LinkScene(scene, chain: [scene.fleet.roster, scene.roster, expiring])
  let (session, helloID) = try await link.opened()
  let told = Mutex<[GatewayStanding]>([])
  link.gateway.sessions.observeStanding { standing, _ in told.withLock { $0.append(standing) } }
  scene.clock.advance(by: 60)
  link.harness.hold()
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  let answer = try await link.harness.reply(to: id)
  #expect(answer.status == 200)
  #expect(told.withLock { $0 }.isEmpty)
  #expect(link.harness.ends.isEmpty)
  try await eventually { link.sleepClock.sleeperCount == 1 }
  link.harness.releaseOne(written: written)
  try await eventually { told.withLock { !$0.isEmpty } }
  #expect(told.withLock { $0 }.count == 1)
  #expect(told.withLock { $0 }.first != .serving)
  let ended = LinkMessage.ended(
    requestID: helloID, sessionID: session.sessionID.bytes, reason: "roster_changed")
  #expect(link.harness.ends == (written ? [ended] : []))
  if written { #expect(link.harness.messages.suffix(2) == [.answer(requestID: id, answer), ended]) }
  // The close wait, pending until then, is canceled with the tell.
  try await eventually { link.sleepClock.sleeperCount == 0 }
  link.harness.release()
}

/// A change of the standing judged as a request is answered is told once the link's close wait has passed when that
/// answer is still not written, as to a coordinator that stops reading, and not told again once it is.
@Test(.timeLimit(.minutes(1))) func leavingServingAtARequestIsToldAfterTheCloseWaitWhileItsAnswerIsUnwritten()
  async throws
{
  let scene = try GatewayScene()
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 30)]
  }
  let link = try LinkScene(scene, chain: [scene.fleet.roster, scene.roster, expiring])
  let (session, helloID) = try await link.opened()
  let told = Mutex<[GatewayStanding]>([])
  link.gateway.sessions.observeStanding { standing, _ in told.withLock { $0.append(standing) } }
  scene.clock.advance(by: 60)
  link.harness.hold()
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  #expect(try await link.harness.reply(to: id).status == 200)
  try await eventually { link.sleepClock.sleeperCount == 1 }
  link.sleepClock.advance(by: .seconds(4))
  #expect(link.sleepClock.sleeperCount == 1)
  #expect(told.withLock { $0 }.isEmpty)
  link.sleepClock.advance(by: .seconds(1))
  try await eventually { !told.withLock { $0 }.isEmpty }
  #expect(told.withLock { $0 } == [.modelServeNotHeld])
  #expect(link.harness.ends.isEmpty)
  link.harness.release()
  #expect(
    link.harness.ends == [
      .ended(requestID: helloID, sessionID: session.sessionID.bytes, reason: "roster_changed")
    ])
  #expect(told.withLock { $0 }.count == 1)
}

/// A change of the standing judged as a request is answered is told even when that answer finds no link to be handed
/// to, as when the link ended after the handler gave it: nothing is written, and the change is told at once.
@Test(.timeLimit(.minutes(1))) func leavingServingAtARequestIsToldWhenItsAnswerFindsNoLink() async throws {
  let scene = try GatewayScene()
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 30)]
  }
  let ending = Mutex<RoutedExchanges.Link?>(nil)
  var interleaving = RoutedExchanges.Interleaving()
  interleaving.beforeAnswering = { _ = ending.withLock { $0.take() }?.end() }
  let link = try LinkScene(
    scene, chain: [scene.fleet.roster, scene.roster, expiring], interleaving: interleaving)
  let (session, _) = try await link.opened()
  let told = Mutex<[GatewayStanding]>([])
  link.gateway.sessions.observeStanding { standing, _ in told.withLock { $0.append(standing) } }
  scene.clock.advance(by: 60)
  ending.withLock { $0 = link.link }
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  try await eventually(timeout: .seconds(10)) { told.withLock { !$0.isEmpty } }
  #expect(told.withLock { $0 }.count == 1)
  #expect(told.withLock { $0 }.first != .serving)
  #expect(link.harness.index(ofReplyTo: id) == nil)
  #expect(link.harness.ends.isEmpty)
}
