import CerebryteAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Testing

@testable import CerebryteGateway

// The dialer's side of one link (docs/spec/link.md), on a testing channel: the sign-in and nothing before its answer,
// keeping alive once signed in, the framing it takes and closes for, its answers to the coordinator's closes, and
// reading on while it cannot write.

/// The reply of `message` when it accepts hello `requestID`.
private func accepted(_ requestID: UInt64, in message: LinkMessage) -> LinkReply? {
  guard case .accept(requestID, let reply) = message else { return nil }
  return reply
}

private func problem(_ reason: String) throws -> Data {
  try JSONEncoder().encode(Components.Schemas.Problem(reason: reason))
}

/// The sign-in is the first message, masked, and the link sends nothing else, not a ping of either kind nor a pong,
/// until its answer comes: after 20 s, and after 60 s with nothing heard, it still waits.
@Test(.timeLimit(.minutes(1))) func theSignInIsSentFirstAndNothingElseUntilItsAnswer() async throws {
  let link = try await TestDialedLink()
  #expect(try await link.next() == .signIn(TestDialedLink.signIn))
  try await link.send(serverFrame(.ping, [1, 2]))
  await link.advance(by: Link.pingAfterSeconds + 1)
  await link.advance(by: Link.silenceLimitSeconds - Link.pingAfterSeconds)
  #expect(try await link.nothingWritten())
  #expect(link.channel.isActive)
  try await link.send(.signInAnswer(LinkReply(status: 200, body: Data())))
  try await eventually { link.signedIns == 1 }
  #expect(try await link.nothingWritten())
}

/// An answer that comes before the sign-in is sent, as one written right behind the `101`, answers nothing: the link
/// closes with `1002` before it sends any sign-in, and never opens.
@Test(.timeLimit(.minutes(1))) func anAnswerBeforeTheSignInIsSentClosesTheLink() async throws {
  let link = try await TestDialedLink(started: false)
  try await link.send(.signInAnswer(LinkReply(status: 200, body: Data())))
  link.handle.start()
  #expect(try await link.closeCode() == 1002)
  #expect(try await link.ended().close == .dialer(.protocolError, reason: "protocol_error"))
  await link.channel.testingEventLoop.run()
  #expect(try await link.channel.readOutbound(as: WebSocketFrame.self) == nil)
  #expect(link.signedIns == 0)
}

/// The answer is waited for 75 s: past it the link closes with `1000`, unanswered.
@Test(.timeLimit(.minutes(1))) func aSignInUnansweredFor75SecondsClosesTheLink() async throws {
  let link = try await TestDialedLink()
  #expect(try await link.next() == .signIn(TestDialedLink.signIn))
  await link.advance(by: 74)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.closeCode() == 1000)
  let end = try await link.ended()
  #expect(
    end == LinkEnd(signedIn: false, refusal: nil, close: .dialer(.normal, reason: "sign_in_unanswered")))
  #expect(link.signedIns == 0)
}

/// A refusal is kept with its reason, and the coordinator's `1008` after it answered with `1008`.
@Test(.timeLimit(.minutes(1))) func aRefusalIsKeptAndItsCloseAnswered() async throws {
  let link = try await TestDialedLink()
  _ = try await link.next()
  try await link.send(.signInAnswer(LinkReply(status: 403, body: try problem("wrong_fleet"))))
  try await link.send(serverFrame(.connectionClose, closePayload(1008)))
  #expect(try await link.closeCode() == 1008)
  let end = try await link.ended()
  #expect(end.refusal == SignInRefusal(LinkReply(status: 403, body: try problem("wrong_fleet"))))
  #expect(end.refusal?.reason == "wrong_fleet" && end.refusal?.status == 403)
  #expect(end.close == .listener(code: 1008, answered: 1008, replaced: false))
  #expect(!end.signedIn && link.signedIns == 0)
}

/// A refusal whose close does not follow within 2 s closes the link with `1000`; one whose body is no Problem keeps no
/// reason.
@Test(.timeLimit(.minutes(1))) func aRefusalWithNoCloseIsClosedAfter2Seconds() async throws {
  let link = try await TestDialedLink()
  _ = try await link.next()
  try await link.send(.signInAnswer(LinkReply(status: 503, body: Data("not a problem".utf8))))
  await link.advance(by: 1)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.closeCode() == 1000)
  let end = try await link.ended()
  #expect(end.refusal?.status == 503 && end.refusal?.reason == nil)
  #expect(end.close == .dialer(.normal, reason: "sign_in_refused"))
}

/// Before the sign-in passes, a message other than its answer closes the link with `1002`, and one longer than a
/// refusal can be with `1009`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([LinkMessage.hello(requestID: 1, origin: .direct, sessionHello: Data([1]))], 1002),
    ([.ping(requestID: 1, .ask)], 1002),
    ([.ended(requestID: 1, sessionID: Data(count: 16), reason: "idle")], 1002),
    ([.signInAnswer(LinkReply(status: 503, body: Data(count: 64 << 10)))], 1000),
    ([.signInAnswer(LinkReply(status: 503, body: Data(count: (64 << 10) + 1)))], 1009),
  ] as [([LinkMessage], UInt16)])
func beforeItsSignInPassesTheLinkTakesOnlyItsAnswer(messages: [LinkMessage], code: UInt16) async throws {
  let link = try await TestDialedLink()
  _ = try await link.next()
  for message in messages { try await link.send(message) }
  // A refusal of the largest size is taken, and closed after 2 s.
  if code == 1000 { await link.advance(by: 2) }
  #expect(try await link.closeCode() == code)
}

/// Once signed in, a ping is asked after 20 s with nothing heard and every 20 s after, and 60 s with nothing heard
/// closes the link with `1000`.
@Test(.timeLimit(.minutes(1))) func aSignedInLinkPingsAfter20SecondsAndClosesAfter60() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  await link.advance(by: 19)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.next() == .ping(requestID: 1, .ask))
  await link.advance(by: 20)
  #expect(try await link.next() == .ping(requestID: 2, .ask))
  await link.advance(by: 19)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.closeCode() == 1000)
  #expect(try await link.ended().close == .dialer(.normal, reason: "silent"))
}

/// A ping the coordinator asks is echoed with its id, and a WebSocket ping answered with a pong of its payload.
@Test(.timeLimit(.minutes(1))) func pingsTheCoordinatorAsksAreAnswered() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  try await link.send(.ping(requestID: 7, .ask))
  #expect(try await link.next() == .ping(requestID: 7, .echo))
  try await link.send(serverFrame(.ping, [4, 5]))
  let pong = try await link.nextFrame()
  #expect(pong.opcode == .pong && pong.maskKey != nil && pong.data == ByteBuffer(bytes: [4, 5]))
  try await link.send(.ping(requestID: 1, .echo))
  #expect(try await link.nothingWritten())
}

/// What breaks the framing from the coordinator closes the link: a masked frame, a reserved bit, fragments out of
/// order, a message that does not decode, a kind or an `ended` reason the coordinator does not send, or a hello or
/// frame whose request id does not increase, with `1002`; a text message with `1003`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([serverFrame(.binary, [6, 0, 0, 0, 0, 0, 0, 0, 1, 0], masked: true)], 1002),
    ([serverFrame(.ping, [4, 5], masked: true)], 1002),
    ([serverFrame(.binary, [6, 0, 0, 0, 0, 0, 0, 0, 1, 0], rsv1: true)], 1002),
    ([serverFrame(.continuation, [6])], 1002),
    ([serverFrame(.binary, [6, 0, 0, 0], fin: false), serverFrame(.binary, [0])], 1002),
    ([serverFrame(.binary, [6, 0, 0])], 1002),
    ([serverFrame(.binary, [9, 0, 0, 0, 0, 0, 0, 0, 1])], 1002),
    ([serverFrame(.text, Array("text".utf8))], 1003),
  ] as [([WebSocketFrame], UInt16)])
func framesThatBreakTheFramingCloseTheLink(frames: [WebSocketFrame], code: UInt16) async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  for frame in frames { try await link.send(frame) }
  #expect(try await link.closeCode() == code)
  let sent = try #require(LinkCloseCode(rawValue: code))
  #expect(
    try await link.ended().close == .dialer(sent, reason: code == 1003 ? "text_message" : "protocol_error"))
}

/// A kind only the gateway sends, a second sign-in's answer, an `ended` of a reason only the gateway sends, and a hello
/// or a frame whose request id does not increase each close the link with `1002`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    [LinkMessage.accept(requestID: 1, LinkReply(status: 200, body: Data()))],
    [.answer(requestID: 1, LinkReply(status: 204, body: Data()))],
    [.signInAnswer(LinkReply(status: 200, body: Data()))],
    [.ended(requestID: 1, sessionID: Data(count: 16), reason: "peer_closed")],
    [.ended(requestID: 1, sessionID: Data(count: 16), reason: "closed")],
    [.ended(requestID: 1, sessionID: Data(count: 16), reason: "frame_rejected")],
    [.ended(requestID: 1, sessionID: Data(count: 16), reason: "frame_limit")],
    [.frame(requestID: 2, Data([0, 1])), .frame(requestID: 2, Data([0, 1]))],
    [.frame(requestID: 3, Data([0, 1])), .hello(requestID: 1, origin: .direct, sessionHello: Data([1]))],
  ])
func messagesTheCoordinatorMayNotSendCloseTheLink(messages: [LinkMessage]) async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  for message in messages { try await link.send(message) }
  // An answer to a frame taken may be written before the close.
  while true {
    let frame = try await link.nextFrame()
    guard frame.opcode == .binary else {
      var data = frame.data
      #expect(data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) } == 1002)
      break
    }
  }
  try await link.closed()
}

/// An `ended` of a reason the gateway does not know is taken as an end, and one for a session it does not hold
/// counted, closing nothing.
@Test(.timeLimit(.minutes(1))) func anEndedForNoSessionHeldIsCountedAndClosesNothing() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  try await link.send(.ended(requestID: 1, sessionID: Data(count: 16), reason: "a_later_reason"))
  try await link.send(.ended(requestID: 1, sessionID: Data(count: 16), reason: "answer_lost"))
  try await eventually { link.metrics.value(MetricCatalog.modelLinkUnknownSessionEndsTotal) == 2 }
  #expect(link.metrics.value(MetricCatalog.modelLinkEndsReceivedTotal, ["reason": "other"]) == 1)
  #expect(link.metrics.value(MetricCatalog.modelLinkEndsReceivedTotal, ["reason": "answer_lost"]) == 1)
  #expect(try await link.nothingWritten())
  #expect(link.channel.isActive)
}

/// A message reassembled from fragments is one message; one past the size limit, however it comes, closes the link
/// with `1009`.
@Test(.timeLimit(.minutes(1))) func fragmentsAreReassembledWithinTheSizeLimit() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  let ask = Array(try LinkMessage.ping(requestID: 3, .ask).encoded())
  try await link.send(serverFrame(.binary, Array(ask.prefix(4)), fin: false))
  try await link.send(serverFrame(.continuation, Array(ask.dropFirst(4))))
  #expect(try await link.next() == .ping(requestID: 3, .echo))
  let half = LinkMessage.maximumCount / 2 + 1
  try await link.send(serverFrame(.binary, [3] + Array(repeating: 0, count: half - 1), fin: false))
  try await link.send(serverFrame(.continuation, Array(repeating: 0, count: half)))
  #expect(try await link.closeCode() == 1009)
  #expect(try await link.ended().close == .dialer(.tooLarge, reason: "too_large"))
}

/// A hello whose origin byte is neither origin is answered 400 `invalid_body`, and the link stays open.
@Test(.timeLimit(.minutes(1))) func aHelloOfAnUnknownOriginIsAnsweredAndTheLinkStaysOpen() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  try await link.send(bytes: helloOfUnknownOrigin(1))
  let reply = try #require(accepted(1, in: try await link.next()))
  #expect(reply.status == 400)
  #expect(SignInRefusal(reply).reason == "invalid_body")
  #expect(link.channel.isActive)
  #expect(link.metrics.value(MetricCatalog.modelLinkExchangeRefusalsTotal, ["reason": "unknown_origin"]) == 1)
}

/// A close from the coordinator is answered with its code; one with a code no endpoint may send, or a one-byte
/// payload, with `1002`; one with no code with none. `replaced` is told by its reason text on a `1000`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (closePayload(1000), 1000, LinkEnd.Close.listener(code: 1000, answered: 1000, replaced: false)),
    (closePayload(1000, "replaced"), 1000, .listener(code: 1000, answered: 1000, replaced: true)),
    (closePayload(1008, "replaced"), 1008, .listener(code: 1008, answered: 1008, replaced: false)),
    (closePayload(1001), 1001, .listener(code: 1001, answered: 1001, replaced: false)),
    (closePayload(1014), 1014, .listener(code: 1014, answered: 1014, replaced: false)),
    (closePayload(4999), 4999, .listener(code: 4999, answered: 4999, replaced: false)),
    (closePayload(1004), 1002, .listener(code: 1004, answered: 1002, replaced: false)),
    (closePayload(1015), 1002, .listener(code: 1015, answered: 1002, replaced: false)),
    (closePayload(999), 1002, .listener(code: 999, answered: 1002, replaced: false)),
    (closePayload(5000), 1002, .listener(code: 5000, answered: 1002, replaced: false)),
    ([3], 1002, .listener(code: nil, answered: 1002, replaced: false)),
    ([], nil, .listener(code: nil, answered: nil, replaced: false)),
  ] as [([UInt8], UInt16?, LinkEnd.Close)])
func theCoordinatorsCloseIsAnswered(payload: [UInt8], answered: UInt16?, close: LinkEnd.Close) async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  try await link.send(serverFrame(.connectionClose, payload))
  #expect(try await link.closeCode() == answered)
  #expect(try await link.ended().close == close)
}

/// While the connection takes no more writes the link reads on and serves: it asks no ping, and answers only the latest
/// WebSocket ping and `ping` asked once it can write again. It never stops reading.
@Test(.timeLimit(.minutes(1))) func aLinkThatCannotWriteReadsOnAndAnswersOnlyTheLatestPing() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  link.writable(false)
  for index in 0..<100 { try await link.send(serverFrame(.ping, [UInt8(index)])) }
  for id in 1...50 as ClosedRange<UInt64> { try await link.send(.ping(requestID: id, .ask)) }
  try await link.send(bytes: helloOfUnknownOrigin(1))
  await link.advance(by: Link.pingAfterSeconds)
  // The hello was read and answered, as an exchange is while the link cannot write: the connection queues it.
  let reply = try #require(accepted(1, in: try await link.next()))
  #expect(reply.status == 400)
  #expect(try await link.nothingWritten())
  #expect(link.metrics.value(MetricCatalog.modelLinkEchoesCoalescedTotal) == Double(99 + 49))
  link.writable(true)
  let pong = try await link.nextFrame()
  #expect(pong.opcode == .pong && pong.data == ByteBuffer(bytes: [99]))
  #expect(try await link.next() == .ping(requestID: 50, .echo))
  #expect(try await link.nothingWritten())
  #expect(link.autoRead == nil)
  #expect(link.channel.isActive)
}

/// Past 1,024 answers given at once and unwritten, the next hello closes the link with `1008`, for its answers going
/// unwritten.
@Test(.timeLimit(.minutes(1))) func answersGivenAtOnceAndUnwrittenPastTheBoundCloseTheLink() async throws {
  let link = try await TestDialedLink()
  try await link.signIn()
  let held = link.held
  try await link.channel.testingEventLoop.executeInContext { held.holding = true }
  for id in 1...UInt64(RoutedExchanges.answersAtOnceUnwritten) {
    try await link.send(bytes: helloOfUnknownOrigin(id))
  }
  #expect(link.channel.isActive)
  try await link.send(bytes: helloOfUnknownOrigin(UInt64(RoutedExchanges.answersAtOnceUnwritten) + 1))
  #expect(try await link.ended().close == .dialer(.refused, reason: "answers_unwritten"))
  var code: UInt16?
  while code == nil {
    let frame = try await link.nextFrame()
    guard frame.opcode == .connectionClose else { continue }
    var data = frame.data
    code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
  }
  #expect(code == 1008)
}

/// However the link ends, the sessions it owed an answer end, `link_closed`, before the dialer is told it ended.
@Test(.timeLimit(.minutes(1))) func aLinkThatEndsEndsTheSessionsItOwedFirst() async throws {
  let link = try await TestDialedLink(
    settings: {
      var settings = GatewaySettings()
      settings.linkExchangesInFlight = GatewaySettings.linkExchangesInFlightRange.lowerBound
      return settings
    }())
  try await link.signIn()
  let initiator = try link.link.initiator()
  let held = link.held
  try await link.channel.testingEventLoop.executeInContext { held.holding = true }
  try await link.send(.hello(requestID: 1, origin: .direct, sessionHello: initiator.hello))
  let reply = try #require(accepted(1, in: try await link.next()))
  #expect(reply.status == 200)
  #expect(link.link.store.holds(initiator.sessionID))
  try await link.channel.close()
  let end = try await link.ended()
  #expect(end.sessionsEnded == 1 && end.close == .dropped && end.signedIn)
  #expect(!link.link.store.holds(initiator.sessionID))
  #expect(
    link.metrics.value(MetricCatalog.modelLinkExchangesTotal, ["kind": "hello", "result": "abandoned"]) == 1)
}

/// A link that cannot be added to its connection, as one closed right behind its `101`, fails its end rather than
/// leave it for no one to complete.
@Test(.timeLimit(.minutes(1))) func aLinkAddedToAClosedConnectionFailsItsEnd() async throws {
  let link = try LinkScene(try GatewayScene())
  let environment = DialedLinkEnvironment(
    signIn: TestDialedLink.signIn, exchanges: link.exchanges, metrics: link.gateway.metrics, signedIn: {})
  let channel = EmbeddedChannel()
  try await channel.close()
  // The closed pipeline lets go of its handlers on the loop's next turn.
  channel.embeddedEventLoop.run()
  #expect(throws: ChannelError.self) { try DialedLink.add(environment, to: channel) }
}
