import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteGateway

// The gateway's side of its link's exchanges (docs/spec/link.md): each hello and frame answered through its sessions,
// the limit on exchanges in flight, the order of request ids, and the sessions a link that ends owed an answer.

/// The Problem `reply` holds, as the coordinator reads it to pass it back.
private func problem(_ reply: LinkReply) throws -> RoutedProblem { try #require(RoutedProblem(reply)) }

// MARK: Mapping

/// A hello is answered with its accept, a finish with 204 and no body, and a request with 200 and the response frame,
/// which names the request's session, carries the counter the gateway's direction has reached, and opens.
@Test(.timeLimit(.minutes(1))) func helloFinishAndRequestAreAnsweredAsTheirOperations() async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, _) = try await link.opened()
  var counters: [UInt32] = []
  for _ in 0..<2 {
    let answer = try await link.frame(try session.seal(LinkScene.request))
    #expect(answer.status == 200)
    let header = try #require(Frame.header(of: answer.body))
    #expect(header.sessionID == session.sessionID)
    #expect(header.type == .response)
    counters.append(header.counter)
    guard case .response(let response) = try session.open(answer.body) else {
      throw RoutedExchangesTestError.unexpected("no response")
    }
    #expect(response.status == 404)
  }
  #expect(counters[1] == counters[0] + 1)
  #expect(link.harness.ends.isEmpty)
}

/// A hello the gateway refuses is answered with its Problem in place of an accept, which the coordinator passes back.
@Test(.timeLimit(.minutes(1))) func aRefusedHelloIsAnsweredWithItsProblem() async throws {
  let link = try LinkScene(try GatewayScene())
  let initiator = try link.initiator()
  _ = try await link.hello(initiator)
  let (_, copy) = try await link.hello(initiator)
  #expect(copy.status == 409)
  #expect(try problem(copy).reason == "replayed")
}

/// A close is answered 204 with no body, and the session's `ended`, `peer_closed`, follows under its hello's id.
@Test(.timeLimit(.minutes(1))) func aCloseIsAnswered204AndItsEndFollows() async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, helloID) = try await link.opened()
  let closeID = link.nextRequestID()
  #expect(link.link.frame(requestID: closeID, try #require(session.close())) == .taken)
  #expect(try await link.harness.reply(to: closeID) == LinkReply(status: 204, body: Data()))
  try await eventually { !link.harness.ends.isEmpty }
  #expect(
    link.harness.ends == [
      .ended(requestID: helloID, sessionID: session.sessionID.bytes, reason: "peer_closed")
    ])
}

/// A frame of no session the gateway holds is `session_unknown`; one over the largest frame `body_too_large`, before
/// anything of it is read.
@Test(.timeLimit(.minutes(1))) func framesOfNoSessionOrTooLargeAreRefused() async throws {
  let link = try LinkScene(try GatewayScene())
  let (session, _) = try await link.opened()
  let stranger = try await link.opened(as: Fleet.laptop)
  #expect(link.store.end(stranger.session.sessionID, .linkClosed))
  let unknown = try await link.frame(try stranger.session.seal(LinkScene.request))
  #expect(unknown.status == 401)
  #expect(try problem(unknown).reason == "session_unknown")
  let tooLarge = try await link.frame(Data(repeating: 0, count: Frame.maximumCount + 1))
  #expect(tooLarge.status == 413)
  #expect(try problem(tooLarge).reason == "body_too_large")
  // The session is untouched by either.
  #expect(try await link.frame(try session.seal(LinkScene.request)).status == 200)
}

/// A hello whose origin byte is neither origin is answered 400 `invalid_body`, and the link goes on.
@Test(.timeLimit(.minutes(1))) func aHelloOfAnUnknownOriginIsRefusedAndTheLinkGoesOn() async throws {
  let link = try LinkScene(try GatewayScene())
  let id = link.nextRequestID()
  #expect(link.link.helloOfUnknownOrigin(requestID: id) == .refusedOrigin)
  let refused = try await link.harness.reply(to: id)
  #expect(refused.status == 400)
  #expect(try problem(refused).reason == "invalid_body")
  _ = try await link.opened()
}

/// A session opened through the relay keeps its origin: its frames are taken from there, as the table finds it only
/// from its own origin.
@Test(.timeLimit(.minutes(1))) func aRelayedSessionsFramesAreTakenFromItsOrigin() async throws {
  let scene = try GatewayScene()
  let relayed = try scene.fleet.successor(of: scene.roster) { document in
    document.relay = RosterRelay(id: "0123456789abcdef0123456789abcdef", origins: ["https://example.com"])
    for index in document.identities.indices where document.identities[index].id == Fleet.phone {
      document.identities[index].relay = [.client]
    }
  }
  let link = try LinkScene(scene, chain: [scene.fleet.roster, scene.roster, relayed])
  let (session, _) = try await link.opened(origin: .relay)
  #expect(try await link.frame(try session.seal(LinkScene.request)).status == 200)
}

/// A hello the coordinator took through the relay is held to the relay's rule: one whose signer's roster entry is not
/// marked `client` is refused `relay_not_allowed`, while the same identity's hello taken directly opens.
@Test(.timeLimit(.minutes(1))) func aRelayedHelloIsHeldToTheRelaysRule() async throws {
  let scene = try GatewayScene()
  let relayed = try scene.fleet.successor(of: scene.roster) { document in
    document.relay = RosterRelay(id: "0123456789abcdef0123456789abcdef", origins: ["https://example.com"])
  }
  let link = try LinkScene(scene, chain: [scene.fleet.roster, scene.roster, relayed])
  let (_, refused) = try await link.hello(try link.initiator(), origin: .relay)
  #expect(refused.status == 403)
  #expect(try problem(refused).reason == "relay_not_allowed")
  _ = try await link.opened()
}

/// Every Problem the gateway can answer on the link: each refusal of its session table, each it makes itself as a hello
/// opens or a frame is taken, and those of the link's own, an exchange with no place free and an unknown origin.
private let problemsOnTheLink: [GatewayProblem] =
  everySessionRefusal.map { .session($0) }
  + [.sessionUnavailable, .bodyTooLarge, RoutedExchanges.full, .invalidBody(detail: "unknown_origin")]
  + ClockState.allCases.compactMap(\.refusalReason).map { .clockRefused(reason: $0) }

/// Every Problem the gateway can answer on the link is one the coordinator passes back: a status from 400 to 599 and a
/// token reason.
@Test(.timeLimit(.minutes(1)), arguments: problemsOnTheLink)
func everyProblemOnTheLinkIsOneTheCoordinatorPassesBack(refusal: GatewayProblem) throws {
  let response = refusal.sessionResponse
  let passed = try problem(LinkReply(status: UInt16(response.status), body: response.body))
  #expect(passed.status == refusal.status)
  #expect(passed.reason == refusal.reason)
}

/// A read waits no longer than the shortest the coordinator waits for a frame's answer, a second to spare, so a long
/// read is never answered too late.
@Test(.timeLimit(.minutes(1))) func aLongReadFitsTheCoordinatorsWaitForAnAnswer() throws {
  let exchange = try #require(LinkSettings.settings.first { $0.name == "link_exchange_seconds" })
  #expect(ModelRequests.longestWait + 1 < exchange.range.lowerBound)
}

// MARK: Exchanges in flight

/// The settings with the fewest places for exchanges in flight.
private var fewestPlaces: GatewaySettings {
  var settings = GatewaySettings()
  settings.linkExchangesInFlight = GatewaySettings.linkExchangesInFlightRange.lowerBound
  return settings
}

/// Fills every place under the limit with frames whose answers are written and not yet sent.
private func fillPlaces(_ link: LinkScene) async throws {
  for _ in 0..<GatewaySettings.linkExchangesInFlightRange.lowerBound {
    let id = link.nextRequestID()
    #expect(link.link.frame(requestID: id, Data([0, 1])) == .taken)
    _ = try await link.harness.reply(to: id)
  }
}

/// An exchange is in flight until its answer is written whole: one that finds every place taken, hello or frame, is
/// answered at once 503 `responder_unavailable` with nothing done, and the link stays up. Its hello was never held,
/// and its frame never opened, so the same bytes go through once a place is free.
@Test(.timeLimit(.minutes(1))) func anExchangeWithNoPlaceFreeIsAnsweredUnavailableWithNothingDone()
  async throws
{
  let link = try LinkScene(try GatewayScene(), settings: fewestPlaces)
  let (session, _) = try await link.opened()
  let request = try session.seal(LinkScene.request)
  link.harness.hold()
  try await fillPlaces(link)

  let frameID = link.nextRequestID()
  #expect(link.link.frame(requestID: frameID, request) == .refusedFull)
  let busyFrame = try await link.harness.reply(to: frameID)
  #expect(busyFrame.status == 503)
  #expect(try problem(busyFrame).reason == "responder_unavailable")
  let initiator = try link.initiator(as: Fleet.laptop)
  let helloID = link.nextRequestID()
  #expect(link.link.hello(requestID: helloID, origin: .direct, sessionHello: initiator.hello) == .refusedFull)
  let busyHello = try await link.harness.reply(to: helloID)
  #expect(busyHello.status == 503)
  #expect(try problem(busyHello).reason == "responder_unavailable")
  #expect(!link.store.holds(initiator.sessionID))

  link.harness.release()
  let answer = try await link.frame(request)
  #expect(answer.status == 200)
  guard case .response = try session.open(answer.body) else {
    throw RoutedExchangesTestError.unexpected("no response")
  }
  let (_, accept) = try await link.hello(initiator)
  #expect(accept.status == 200)
  #expect(link.harness.ends.isEmpty)
}

/// A frame's place is held until its answer is written whole, not as it is handed to the connection: with every
/// answer handed over and none sent, the next exchange finds no place.
@Test(.timeLimit(.minutes(1))) func aPlaceIsFreedOnlyOnceItsAnswerIsWrittenWhole() async throws {
  let link = try LinkScene(try GatewayScene(), settings: fewestPlaces)
  link.harness.hold()
  try await fillPlaces(link)
  #expect(link.link.frame(requestID: link.nextRequestID(), Data([0, 1])) == .refusedFull)
  link.harness.releaseOne()
  link.harness.hold()
  #expect(link.link.frame(requestID: link.nextRequestID(), Data([0, 1])) == .taken)
}

/// An answer given at once is still written in turn: while 1,024 of them are unwritten, the most exchanges any
/// coordinator may hold in flight, the next hello or frame is not taken, nothing is written for it, and the link is to
/// be closed, `1008`. The exchanges in flight are bounded on their own: with every answer given at once unwritten, a
/// frame still takes a free place.
@Test(.timeLimit(.minutes(1))) func answersGivenAtOnceAndUnwrittenAreBounded() async throws {
  #expect(RoutedExchanges.answersAtOnceUnwritten == 1_024)
  let link = try LinkScene(try GatewayScene(), settings: fewestPlaces)
  link.harness.hold()
  for _ in 0..<RoutedExchanges.answersAtOnceUnwritten {
    #expect(link.link.helloOfUnknownOrigin(requestID: link.nextRequestID()) == .refusedOrigin)
  }
  let written = link.harness.messages.count
  #expect(link.link.helloOfUnknownOrigin(requestID: link.nextRequestID()) == .close(.answersUnwritten))
  #expect(link.harness.messages.count == written)
  try await fillPlaces(link)
  #expect(link.link.frame(requestID: link.nextRequestID(), Data([0, 1])) == .close(.answersUnwritten))
  let initiator = try link.initiator()
  #expect(
    link.link.hello(requestID: link.nextRequestID(), origin: .direct, sessionHello: initiator.hello)
      == .close(.answersUnwritten))
  #expect(link.harness.messages.count == written + Int(GatewaySettings.linkExchangesInFlightRange.lowerBound))
  #expect(!link.store.holds(initiator.sessionID))
  // Once the answers are written, both are free again, and every place taken leaves the answers given at once theirs.
  link.harness.release()
  link.harness.hold()
  try await fillPlaces(link)
  for _ in 0..<RoutedExchanges.answersAtOnceUnwritten {
    #expect(link.link.helloOfUnknownOrigin(requestID: link.nextRequestID()) == .refusedOrigin)
  }
  #expect(link.link.helloOfUnknownOrigin(requestID: link.nextRequestID()) == .close(.answersUnwritten))
}

/// However few places the gateway has, a burst the coordinator may send while the gateway's answers wait to be written
/// does not close the link: with the fewest places and every write held back, the frames past them are answered 503.
@Test(.timeLimit(.minutes(1))) func aBurstPastTheGatewaysPlacesDoesNotCloseTheLink() throws {
  let link = try LinkScene(try GatewayScene(), settings: fewestPlaces)
  link.harness.hold()
  let outcomes = (0..<20).map { _ in link.link.frame(requestID: link.nextRequestID(), Data([0, 1])) }
  let places = Int(GatewaySettings.linkExchangesInFlightRange.lowerBound)
  #expect(outcomes.prefix(places).allSatisfy { $0 == .taken })
  #expect(outcomes.dropFirst(places).allSatisfy { $0 == .refusedFull })
}

/// The link is closed `1008` when answers go unwritten, and `1002` for a message that breaks its rules.
@Test(.timeLimit(.minutes(1))) func eachCloseHasItsCode() {
  #expect(RoutedClose.answersUnwritten.code.rawValue == 1008)
  #expect(RoutedClose.protocolError.code.rawValue == 1002)
}

/// A frame answered at once still names its session: a link that ends before that answer is written whole ends the
/// session, `link_closed`, as any exchange owed an answer does.
@Test(.timeLimit(.minutes(1))) func aSessionOwedAnAnswerGivenAtOnceEndsAsItsLinkEnds() async throws {
  let link = try LinkScene(try GatewayScene(), settings: fewestPlaces)
  let (session, _) = try await link.opened()
  link.harness.hold()
  try await fillPlaces(link)
  #expect(
    link.link.frame(requestID: link.nextRequestID(), try session.seal(LinkScene.request)) == .refusedFull)
  #expect(link.link.end() == 1)
  #expect(!link.store.holds(session.sessionID))
  #expect(
    link.scene.log.entries("session_closed").map { $0.metadata["reason"]?.description } == ["link_closed"])
}

/// An answer handed to the link before the coordinator ended its session is written, and holds its place until it is.
@Test(.timeLimit(.minutes(1))) func anAnswerHandedOverHoldsItsPlaceAfterTheCoordinatorsEnded() async throws {
  let link = try LinkScene(try GatewayScene(), settings: fewestPlaces)
  let (session, _) = try await link.opened()
  link.harness.hold()
  let id = link.nextRequestID()
  #expect(link.link.frame(requestID: id, try session.seal(LinkScene.request)) == .taken)
  #expect(try await link.harness.reply(to: id).status == 200)
  #expect(link.link.ended(sessionID: session.sessionID.bytes, reason: "answer_lost") == .ended)
  for _ in 1..<GatewaySettings.linkExchangesInFlightRange.lowerBound {
    let filler = link.nextRequestID()
    #expect(link.link.frame(requestID: filler, Data([0, 1])) == .taken)
    _ = try await link.harness.reply(to: filler)
  }
  #expect(link.link.frame(requestID: link.nextRequestID(), Data([0, 1])) == .refusedFull)
}

// MARK: Order

/// The frames of one session are opened in the order they were read, each taken before the one before it is answered:
/// a finish, a request and a close sent back to back, the close always taken, after the request, whose answer is its
/// response or, once the close ended the session, `session_unknown`. Each session's end is told after both answers.
@Test(.timeLimit(.minutes(1))) func theFramesOfASessionAreOpenedInTheOrderTheyWereRead() async throws {
  var settings = GatewaySettings()
  settings.rateLimits.handshakesPerMinute = 120
  let link = try LinkScene(try GatewayScene(), settings: settings)
  let peers = [Fleet.phone, Fleet.laptop]
  let trials = 150
  for trial in 0..<trials {
    let initiator = try link.initiator(as: peers[trial % peers.count])
    let (_, accept) = try await link.hello(initiator)
    #expect(accept.status == 200)
    let (session, finish) = try initiator.accept(accept.body)
    let frames = [finish, try session.seal(LinkScene.request), try #require(session.close())]
    let ids = frames.map { _ in link.nextRequestID() }
    for (id, frame) in zip(ids, frames) { #expect(link.link.frame(requestID: id, frame) == .taken) }
    #expect(try await link.harness.reply(to: ids[0]) == LinkReply(status: 204, body: Data()))
    #expect(
      try await link.harness.reply(to: ids[2]) == LinkReply(status: 204, body: Data()), "trial \(trial)")
    let answer = try await link.harness.reply(to: ids[1])
    if answer.status != 200 { #expect(try problem(answer).reason == "session_unknown") }
  }
  try await eventually { link.harness.ends.count == trials }
  for case .ended(_, _, let reason) in link.harness.ends { #expect(reason == "peer_closed") }
}

/// A handler still answering a frame as its link ends, or as the coordinator ends its session, is canceled: a model
/// read waiting on its reply stops, so its request, read no longer, is abandoned as one no one reads.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aHandlerAnsweringAsItsLinkEndsIsCanceled(byTheCoordinator: Bool) async throws {
  let scene = try GatewayScene()
  let link = try LinkScene(scene, transport: FakeTransport([], gate: Gate()))
  defer { link.gateway.requests.endAll(because: .stopped) }
  let id = try link.gateway.start(try scene.start()).get()
  let (session, _) = try await link.opened(as: Fleet.laptop)
  let read = SessionRequest(
    method: "GET", path: "/model/requests/\(ModelRequests.text(of: id))/stream?offset=0&wait=25")
  let readID = link.nextRequestID()
  #expect(link.link.frame(requestID: readID, try session.seal(read)) == .taken)
  try await Task.sleep(for: .milliseconds(100))
  // The read waits for bytes of the reply, which the provider never sends.
  #expect(link.harness.index(ofReplyTo: readID) == nil)
  if byTheCoordinator {
    #expect(link.link.ended(sessionID: session.sessionID.bytes, reason: "answer_lost") == .ended)
  } else {
    #expect(link.link.end() == 1)
  }
  // Well within the read's own 25 s, which would end an uncanceled read too.
  try await eventually(timeout: .seconds(10)) {
    scene.clock.advance(by: TimeInterval(GatewaySettings().modelReplyAbandonSeconds))
    link.gateway.requests.sweep()
    return try link.gateway.row(id)?.state == "abandoned"
  }
}

// MARK: Request ids

/// Request ids increase strictly across a link's hellos and frames: one reused or lower breaks the link's rules,
/// `1002`. A new link starts its own.
@Test(.timeLimit(.minutes(1))) func aRequestIdThatDoesNotIncreaseIsAProtocolError() async throws {
  let link = try LinkScene(try GatewayScene())
  let initiator = try link.initiator()
  #expect(link.link.hello(requestID: 5, origin: .direct, sessionHello: initiator.hello) == .taken)
  #expect(link.link.frame(requestID: 5, Data([0])) == .close(.protocolError))
  #expect(link.link.frame(requestID: 4, Data([0])) == .close(.protocolError))
  #expect(link.link.helloOfUnknownOrigin(requestID: 5) == .close(.protocolError))
  #expect(link.link.frame(requestID: 6, Data([0])) == .taken)
  link.link.end()
  #expect(link.link.frame(requestID: 7, Data([0])) == .linkEnded)
  let next = link.exchanges.open(LinkHarness())
  #expect(next.frame(requestID: 1, Data([0])) == .taken)
}

// MARK: Drops

/// As a link ends, only the sessions with an exchange read on it whose answer was not written whole end, as
/// `link_closed`, with nothing sent: an answer handed over and not sent, or one whose write failed. A session with
/// nothing in flight, or whose answer was written, goes on over the next link.
@Test(.timeLimit(.minutes(1))) func aLinkThatEndsEndsOnlyTheSessionsItOwedAnAnswer() async throws {
  let link = try LinkScene(try GatewayScene())
  let failed = try await link.opened(as: Fleet.phone).session
  let owed = try await link.opened(as: Fleet.phone).session
  let idle = try await link.opened(as: Fleet.laptop).session
  let answered = try await link.opened(as: Fleet.laptop).session
  _ = try answered.open(try await link.frame(try answered.seal(LinkScene.request)).body)
  link.harness.hold()
  _ = try await link.frame(try failed.seal(LinkScene.request))
  _ = try await link.frame(try owed.seal(LinkScene.request))
  link.harness.releaseOne(written: false)
  let before = link.harness.messages.count
  #expect(link.link.end() == 2)
  #expect(link.harness.messages.count == before)
  for ended in [failed, owed] { #expect(!link.store.holds(ended.sessionID)) }
  let closed = link.scene.log.entries("session_closed").map { $0.metadata["reason"]?.description }
  #expect(closed == ["link_closed", "link_closed"])
  // The answer held back is written whole only after its link ended: it frees nothing on the next.
  link.harness.release()

  let next = LinkHarness()
  let carried = link.exchanges.open(next)
  for survivor in [idle, answered] {
    let id = link.nextRequestID()
    #expect(carried.frame(requestID: id, try survivor.seal(LinkScene.request)) == .taken)
    #expect(try await next.reply(to: id).status == 200)
  }
  #expect(next.ends.isEmpty)
}

/// A new link replaces the one held, which ends as if it dropped: a session it owed an answer ends, `link_closed`,
/// and the old link takes nothing more.
@Test(.timeLimit(.minutes(1))) func aNewLinkEndsTheSessionsTheOneItReplacesOwedAnAnswer() async throws {
  let link = try LinkScene(try GatewayScene())
  let owed = try await link.opened().session
  let idle = try await link.opened(as: Fleet.laptop).session
  link.harness.hold()
  _ = try await link.frame(try owed.seal(LinkScene.request))
  let next = LinkHarness()
  let replacing = link.exchanges.open(next)
  #expect(!link.store.holds(owed.sessionID))
  #expect(link.store.holds(idle.sessionID))
  #expect(
    link.scene.log.entries("session_closed").map { $0.metadata["reason"]?.description } == ["link_closed"])
  #expect(link.link.frame(requestID: link.nextRequestID(), Data([0, 1])) == .linkEnded)
  let id = link.nextRequestID()
  #expect(replacing.frame(requestID: id, try idle.seal(LinkScene.request)) == .taken)
  #expect(try await next.reply(to: id).status == 200)
}

/// A hello whose session the table holds as its link ends is owed its accept, which is never written: its session
/// ends.
@Test(.timeLimit(.minutes(1))) func aHelloOpenedAsItsLinkEndsEndsItsSession() async throws {
  let ending = Mutex<RoutedExchanges.Link?>(nil)
  let link = try LinkScene(
    try GatewayScene(),
    interleaving: RoutedExchanges.Interleaving(afterOpened: { _ in ending.withLock { $0 }?.end() }))
  ending.withLock { $0 = link.link }
  let initiator = try link.initiator()
  let id = link.nextRequestID()
  #expect(link.link.hello(requestID: id, origin: .direct, sessionHello: initiator.hello) == .taken)
  try await eventually { !link.scene.log.entries("session_closed").isEmpty }
  #expect(!link.store.holds(initiator.sessionID))
  #expect(link.scene.log.entries("session_closed").first?.metadata["reason"] == "link_closed")
  #expect(link.harness.index(ofReplyTo: id) == nil)
  #expect(!link.exchanges.isAccepted(initiator.sessionID))
}

/// A session that ends after the table held it and before the link held it is told nothing, and let go: its accept
/// is still written.
@Test(.timeLimit(.minutes(1))) func aSessionEndedBeforeTheLinkHeldItIsToldNothing() async throws {
  let store = Mutex<SessionStore?>(nil)
  let link = try LinkScene(
    try GatewayScene(),
    interleaving: RoutedExchanges.Interleaving(afterOpened: { id in
      store.withLock { $0 }?.end(id, .rosterEntryChanged)
    }))
  store.withLock { $0 = link.store }
  let initiator = try link.initiator()
  let (_, accept) = try await link.hello(initiator)
  #expect(accept.status == 200)
  #expect(!link.store.holds(initiator.sessionID))
  #expect(!link.exchanges.isAccepted(initiator.sessionID))
  #expect(link.harness.ends.isEmpty)
}

enum RoutedExchangesTestError: Error {
  case unexpected(String)
}
