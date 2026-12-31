import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Logging
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Synchronization
import Testing

@testable import CerebryteCoordinator

// A gateway link's handler on its own, on an event loop whose time moves only when a test moves it: its sign-in,
// keeping it alive, its framing and its exchanges (docs/spec/link.md).

/// A frame the coordinator sends on the link.
private let request = LinkRequest.frame(Data([1, 2, 3]))

// MARK: The sign-in

/// A link whose sign-in has not passed within `link_sign_in_seconds` of its upgrade is closed with `1008`, having sent
/// nothing before.
@Test(.timeLimit(.minutes(1))) func aLinkThatDoesNotSignInInTimeIsClosedRefused() async throws {
  let link = try await TestLink()
  await link.advance(by: LinkSettings().signInSeconds - 1)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.closeCode() == 1008)
  #expect(link.closes(.refused) == 1)
  #expect(link.closeReasons == ["sign_in_deadline"])
  #expect(link.reports.closed == 1)
}

/// The deadline is for the sign-in to arrive: one that arrived in time and is still being checked as it passes is
/// answered once its check is done.
@Test(.timeLimit(.minutes(1))) func aSignInThatArrivedInTimeIsCheckedPastTheDeadline() async throws {
  let gate = SignInGate()
  let link = try await TestLink { _, _ in
    await gate.wait()
    return .held(signer: Fleet.linux, lapsesIn: nil)
  }
  await link.advance(by: LinkSettings().signInSeconds - 1)
  try await link.send(.signIn(Data("sign-in".utf8)))
  await link.advance(by: 1)
  #expect(try await link.nothingWritten())
  gate.open()
  #expect(try await link.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  #expect(link.channel.isActive)
}

/// A sign-in whose check is not decided within `link_sign_in_seconds` of its arrival closes the link with `1008`, so
/// a check that never ends cannot hold it open.
@Test(.timeLimit(.minutes(1))) func aSignInNotDecidedInTimeIsClosedRefused() async throws {
  let gate = SignInGate()
  let link = try await TestLink { _, _ in
    await gate.wait()
    return .held(signer: Fleet.linux, lapsesIn: nil)
  }
  await link.advance(by: 5)
  try await link.send(.signIn(Data("sign-in".utf8)))
  await link.advance(by: LinkSettings().signInSeconds - 1)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.closeCode() == 1008)
  #expect(link.closeReasons == ["sign_in_deadline"])
  gate.open()
}

/// A sign-in its gateway's link is held under is decided already, so a deadline that passes before its answer is sent
/// closes nothing: the gateway is never left with no link while the sign-in counts as accepted.
@Test(.timeLimit(.minutes(1))) func aHeldSignInIsAnsweredThoughItsDeadlinePasses() async throws {
  let gate = SignInGate()
  let held = Mutex(false)
  let link = try await TestLink { _, handle in
    held.withLock { $0 = handle.takeHold() }
    await gate.wait()
    return .held(signer: Fleet.linux, lapsesIn: nil)
  }
  try await link.send(.signIn(Data("sign-in".utf8)))
  try await eventually { held.withLock { $0 } }
  await link.advance(by: 2 * LinkSettings().signInSeconds)
  #expect(try await link.nothingWritten())
  gate.open()
  #expect(try await link.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  #expect(link.channel.isActive)
  #expect(link.closeReasons.isEmpty)
}

/// Before its sign-in passes, the link writes nothing: a WebSocket ping, however many, is not answered, and a pong
/// changes nothing.
@Test(.timeLimit(.minutes(1))) func aLinkNotSignedInAnswersNoPing() async throws {
  let gate = SignInGate()
  let link = try await TestLink { _, _ in
    await gate.wait()
    return .held(signer: Fleet.linux, lapsesIn: nil)
  }
  for _ in 0..<1000 { try await link.send(frame(.ping, Array(repeating: 7, count: 125))) }
  try await link.send(frame(.pong, [1]))
  #expect(try await link.nothingWritten())
  try await link.send(.signIn(Data("sign-in".utf8)))
  for _ in 0..<10 { try await link.send(frame(.ping, [7])) }
  #expect(try await link.nothingWritten())
  gate.open()
  #expect(try await link.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  #expect(try await link.nothingWritten())
  #expect(link.metrics.value(MetricCatalog.linkQueuedBytes) == 0)
  #expect(link.channel.isActive)
}

/// Before its sign-in passes, a message is held to the largest a sign-in can be: one longer closes the link with
/// `1009`, whole or in fragments.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aMessageBeforeTheSignInIsHeldToTheLargestSignIn(fragmented: Bool) async throws {
  let largest = Array(try LinkMessage.signIn(Data(count: GatewaySignIn.maximumCount)).encoded())
  let fits = try await TestLink()
  try await fits.send(frame(.binary, largest))
  #expect(try await fits.next() == .signInAnswer(LinkReply(status: 200, body: Data())))

  let link = try await TestLink()
  let over = largest + [0]
  if fragmented {
    try await link.send(frame(.binary, Array(over.prefix(100)), fin: false))
    try await link.send(frame(.continuation, Array(over.dropFirst(100))))
  } else {
    try await link.send(frame(.binary, over))
  }
  #expect(try await link.closeCode() == 1009)
  #expect(link.closeReasons == ["too_large"])
}

/// A refused sign-in is answered with its Problem, and the link then closed with `1008`.
@Test(.timeLimit(.minutes(1))) func aRefusedSignInIsAnsweredThenClosed() async throws {
  let problem = LinkReply(status: 401, body: Data(#"{"reason":"invalid_signature"}"#.utf8))
  let link = try await TestLink { _, _ in .refused(problem) }
  try await link.send(.signIn(Data("sign-in".utf8)))
  #expect(try await link.next() == .signInAnswer(problem))
  #expect(try await link.closeCode() == 1008)
  #expect(link.closeReasons == ["sign_in_refused"])
}

/// The first message must be the sign-in, and nothing may come while it is checked: either closes the link with
/// `1002`, as does a second sign-in once it has passed.
@Test(.timeLimit(.minutes(1)), arguments: ["first", "while checked", "again"])
func aMessageOutOfTurnAroundTheSignInBreaksTheLink(turn: String) async throws {
  let gate = SignInGate()
  let link = try await TestLink { _, _ in
    if turn == "while checked" { await gate.wait() }
    return .held(signer: Fleet.linux, lapsesIn: nil)
  }
  switch turn {
  case "first":
    try await link.send(.ping(requestID: 1, .ask))
  case "while checked":
    try await link.send(.signIn(Data("sign-in".utf8)))
    try await link.send(.ping(requestID: 1, .ask))
  default:
    try await link.signIn()
    try await link.send(.signIn(Data("sign-in".utf8)))
  }
  #expect(try await link.closeCode() == 1002)
  gate.open()
  #expect(link.closes(.protocolError) == 1)
}

/// Once signed in, the link tells the coordinator when its signer's serving lapses, and not before.
@Test(.timeLimit(.minutes(1))) func aHeldLinkIsCheckedAgainOnceItsSignersServingLapses() async throws {
  let link = try await TestLink { _, _ in .held(signer: Fleet.linux, lapsesIn: 30) }
  try await link.signIn()
  await link.advance(by: 15)
  try await link.send(.ping(requestID: 1, .echo))
  await link.advance(by: 14)
  #expect(link.reports.lapsed == 0)
  await link.advance(by: 1)
  try await eventually { link.reports.lapsed == 1 }
  link.handle.serve(lapsingIn: 10)
  await link.advance(by: 10)
  try await eventually { link.reports.lapsed == 2 }
}

/// A check of the held link that comes while its sign-in is still being answered is kept: the earlier of its lapse
/// and the sign-in's counts once the answer is sent, whichever came first.
@Test(.timeLimit(.minutes(1)), arguments: [(10, 60), (60, 10), (nil, 10)] as [(Int64?, Int64)])
func aCheckBeforeTheSignInsAnswerKeepsTheEarlierLapse(checked: Int64?, signedIn: Int64) async throws {
  let gate = SignInGate()
  let link = try await TestLink { _, _ in
    await gate.wait()
    return .held(signer: Fleet.linux, lapsesIn: signedIn)
  }
  try await link.send(.signIn(Data("sign-in".utf8)))
  link.handle.serve(lapsingIn: checked)
  await link.advance(by: 0)
  gate.open()
  #expect(try await link.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  let earlier = min(checked ?? signedIn, signedIn)
  await link.advance(by: earlier - 1)
  #expect(link.reports.lapsed == 0)
  await link.advance(by: 1)
  try await eventually { link.reports.lapsed == 1 }
}

// MARK: Keeping alive

/// A link with no message from the gateway for 20 s is pinged, and again each 20 s after; 60 s with none closes it
/// with `1000`. A message restarts the count; WebSocket's own control frames do not.
@Test(.timeLimit(.minutes(1))) func aSilentLinkIsPingedThenClosed() async throws {
  let link = try await TestLink()
  try await link.signIn()
  await link.advance(by: 19)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.next() == .ping(requestID: 1, .ask))
  try await link.send(.ping(requestID: 1, .echo))
  await link.advance(by: 19)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  #expect(try await link.next() == .ping(requestID: 2, .ask))
  try await link.send(frame(.ping, [7]))
  #expect(try await link.nextFrame().opcode == .pong)
  await link.advance(by: 20)
  #expect(try await link.next() == .ping(requestID: 3, .ask))
  await link.advance(by: 19)
  #expect(try await link.nothingWritten())
  await link.advance(by: 1)
  let payload = try await link.closePayload()
  #expect(payload.code == 1000)
  #expect(payload.text.isEmpty)
  #expect(link.closes(.normal) == 1)
  #expect(link.closeReasons == ["silent"])
}

/// A ping the gateway asks is echoed with its id; an echo, or an `ended`, while no session is routed, changes nothing.
@Test(.timeLimit(.minutes(1))) func aPingAskedIsEchoed() async throws {
  let link = try await TestLink()
  try await link.signIn()
  try await link.send(.ping(requestID: 41, .ask))
  #expect(try await link.next() == .ping(requestID: 41, .echo))
  try await link.send(.ended(requestID: 3, sessionID: Data(repeating: 1, count: 16), reason: "closed"))
  try await link.send(.ping(requestID: 42, .echo))
  #expect(try await link.nothingWritten())
  #expect(link.channel.isActive)
}

/// While the connection takes no more writes, the link reads nothing more from it, and answers only the latest
/// WebSocket ping and the latest `ping` asked, once it takes writes again (RFC 6455 §5.5.3); so a gateway that sends
/// and does not read cannot make the link queue without bound.
@Test(.timeLimit(.minutes(1)))
func aLinkThatCannotWriteReadsNothingAndAnswersOnlyTheLatestPing() async throws {
  let link = try await TestLink()
  try await link.signIn()
  link.channel.isWritable = false
  link.channel.pipeline.fireChannelWritabilityChanged()
  for index in 0..<1000 { try await link.send(frame(.ping, [UInt8(index % 256), UInt8(index / 256)])) }
  for id in 1...100 as ClosedRange<UInt64> { try await link.send(.ping(requestID: id, .ask)) }
  #expect(try await link.nothingWritten())
  #expect(link.autoRead == false)
  link.channel.isWritable = true
  link.channel.pipeline.fireChannelWritabilityChanged()
  let pong = try await link.nextFrame()
  #expect(pong.opcode == .pong && pong.data == ByteBuffer(bytes: [UInt8(999 % 256), UInt8(999 / 256)]))
  #expect(try await link.next() == .ping(requestID: 100, .echo))
  #expect(try await link.nothingWritten())
  #expect(link.autoRead == true)
}

/// A pong and a `ping` echo are counted as queued until they are sent, as every other message is.
@Test(.timeLimit(.minutes(1))) func pongsAndEchoesAreCountedAsQueued() async throws {
  let link = try await TestLink()
  try await link.signIn()
  try await link.channel.testingEventLoop.executeInContext { link.held.holding = true }
  try await link.send(frame(.ping, Array(repeating: 7, count: 125)))
  try await link.send(.ping(requestID: 1, .ask))
  let echo = try LinkMessage.ping(requestID: 1, .echo).encoded().count
  #expect(link.metrics.value(MetricCatalog.linkQueuedBytes) == Double(125 + echo))
  try await link.channel.testingEventLoop.executeInContext { link.held.release() }
  #expect(link.metrics.value(MetricCatalog.linkQueuedBytes) == 0)
}

/// The coordinator stopping closes its links with `1000`.
@Test(.timeLimit(.minutes(1))) func aLinkIsClosedNormallyAsTheCoordinatorStops() async throws {
  let link = try await TestLink()
  try await link.signIn()
  link.channel.pipeline.fireUserInboundEventTriggered(ChannelShouldQuiesceEvent())
  #expect(try await link.closeCode() == 1000)
  #expect(link.closeReasons == ["shutdown"])
}

/// A gateway that shuts its side of the connection has left the link: it is closed, with no close of the
/// coordinator's counted, and let go.
@Test(.timeLimit(.minutes(1))) func aGatewayThatShutsItsSideHasLeftTheLink() async throws {
  let link = try await TestLink()
  try await link.signIn()
  link.channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
  try await link.channel.closeFuture.get()
  #expect(link.closeReasons == ["dropped"])
  #expect(link.metrics.value(MetricCatalog.gatewayLinkClosesTotal, ["code": "1000"]) == nil)
  #expect(link.reports.closed == 1)
}

/// The gateway's close is answered with its own code, when it is one an endpoint may send, and counted as none of the
/// coordinator's; a close with no code is answered with none.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014, 3000, 4999] as [UInt16])
func theGatewaysCloseIsEchoed(code: UInt16) async throws {
  let link = try await TestLink()
  try await link.signIn()
  try await link.send(frame(.connectionClose, [UInt8(code >> 8), UInt8(code & 0xFF)]))
  #expect(try await link.closeCode() == code)
  #expect(link.metrics.value(MetricCatalog.gatewayLinkClosesTotal) == nil)
  #expect(link.log.lines("gateway_link_closed").first?["peer_code"] == "\(code)")

  let empty = try await TestLink()
  try await empty.send(frame(.connectionClose, []))
  #expect(try await empty.closeCode() == nil)
  #expect(empty.log.lines("gateway_link_closed").first?["peer_code"] == nil)
}

/// A close with a code no endpoint may send, or with a one-byte payload, breaks the framing: it is answered with
/// `1002`, counted as the coordinator's.
@Test(
  .timeLimit(.minutes(1)),
  // 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000 and 65535, and a payload too short for any code.
  arguments: [
    [0x03, 0xE7], [0x03, 0xEC], [0x03, 0xED], [0x03, 0xEE], [0x03, 0xF7], [0x03, 0xF8], [0x0B, 0xB7],
    [0x13, 0x88], [0xFF, 0xFF], [0x03],
  ] as [[UInt8]])
func aCloseWithACodeNoneMaySendIsAnsweredAsAProtocolError(payload: [UInt8]) async throws {
  let link = try await TestLink()
  try await link.signIn()
  try await link.send(frame(.connectionClose, payload))
  #expect(try await link.closeCode() == 1002)
  #expect(link.closes(.protocolError) == 1)
  #expect(link.closeReasons == ["peer_closed"])
}

// MARK: Framing

/// A text message closes the link with `1003`; a frame unmasked, with a reserved bit, or out of order, or a message
/// that does not decode, of a kind the gateway does not send, or an `ended` of a reason only the coordinator sends,
/// with `1002`. Each is counted by its code.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("text", 1003), ("unmasked", 1002), ("reserved bit", 1002), ("stray continuation", 1002),
    ("binary inside a message", 1002), ("short", 1002), ("hello from the gateway", 1002),
    ("frame from the gateway", 1002), ("unknown kind", 1002), ("ended evicted from the gateway", 1002),
    ("ended clock_reset from the gateway", 1002), ("ended answer_lost from the gateway", 1002),
  ] as [(String, UInt16)])
func aFrameThatBreaksTheFramingClosesTheLink(breaking: String, code: UInt16) async throws {
  let link = try await TestLink()
  try await link.signIn()
  let ping = Array(try LinkMessage.ping(requestID: 1, .ask).encoded())
  switch breaking {
  case "text": try await link.send(frame(.text, Array("{}".utf8)))
  case "unmasked": try await link.send(frame(.binary, ping, masked: false))
  case "reserved bit": try await link.send(frame(.binary, ping, rsv1: true))
  case "stray continuation": try await link.send(frame(.continuation, ping))
  case "binary inside a message":
    try await link.send(frame(.binary, Array(ping.prefix(4)), fin: false))
    try await link.send(frame(.binary, Array(ping.dropFirst(4))))
  case "short": try await link.send(frame(.binary, [6, 0, 0]))
  case "hello from the gateway":
    try await link.send(.hello(requestID: 1, origin: .direct, sessionHello: Data([1])))
  case "frame from the gateway": try await link.send(.frame(requestID: 1, Data([1])))
  case "ended evicted from the gateway", "ended clock_reset from the gateway",
    "ended answer_lost from the gateway":
    let reason = breaking.split(separator: " ")[1]
    try await link.send(.ended(requestID: 1, sessionID: Data(count: 16), reason: String(reason)))
  default: try await link.send(frame(.binary, [9, 0, 0, 0, 0, 0, 0, 0, 1]))
  }
  #expect(try await link.closeCode() == code)
  #expect(link.metrics.value(MetricCatalog.gatewayLinkClosesTotal, ["code": "\(code)"]) == 1)
}

/// A message may come in fragments, reassembled into one; reassembled past the largest message, it closes the link
/// with `1009`, as does a frame the decoder refuses by its length.
@Test(.timeLimit(.minutes(1))) func aFragmentedMessageIsHeldToTheSizeLimit() async throws {
  let link = try await TestLink()
  try await link.signIn()
  let ping = Array(try LinkMessage.ping(requestID: 5, .ask).encoded())
  try await link.send(frame(.binary, Array(ping.prefix(3)), fin: false))
  try await link.send(frame(.continuation, Array(ping.dropFirst(3).prefix(3)), fin: false))
  try await link.send(frame(.continuation, Array(ping.dropFirst(6))))
  #expect(try await link.next() == .ping(requestID: 5, .echo))

  let half = [UInt8](repeating: 0, count: LinkMessage.maximumCount / 2 + 1)
  try await link.send(frame(.binary, [3] + half, fin: false))
  #expect(link.channel.isActive)
  try await link.send(frame(.continuation, half))
  #expect(try await link.closeCode() == 1009)

  let refusedByLength = try await TestLink()
  try await refusedByLength.signIn()
  refusedByLength.channel.pipeline.fireErrorCaught(NIOWebSocketError.invalidFrameLength)
  #expect(try await refusedByLength.closeCode() == 1009)
  #expect(refusedByLength.closeReasons == ["too_large"])
}

// MARK: Exchanges

/// Each exchange takes the next request id, from 1, given before it is written; the gateway's answer settles it.
@Test(.timeLimit(.minutes(1))) func anExchangeIsAnsweredByItsRequestID() async throws {
  let link = try await TestLink()
  try await link.signIn()
  let ids = Mutex<[UInt64]>([])
  let hello = link.handle.exchange(.hello(origin: .relay, sessionHello: Data([9]))) { id in
    ids.withLock { $0.append(id) }
  }
  #expect(try await link.next() == .hello(requestID: 1, origin: .relay, sessionHello: Data([9])))
  let frame = link.handle.exchange(request) { id in ids.withLock { $0.append(id) } }
  #expect(try await link.next() == .frame(requestID: 2, Data([1, 2, 3])))
  #expect(link.metrics.value(MetricCatalog.linkExchangesInFlight) == 2)
  let reply = LinkReply(status: 204, body: Data())
  try await link.send(.answer(requestID: 2, reply))
  try await link.send(.accept(requestID: 1, LinkReply(status: 200, body: Data([4]))))
  #expect(try await frame.get() == .answered(reply))
  #expect(try await hello.get() == .answered(LinkReply(status: 200, body: Data([4]))))
  #expect(ids.withLock { $0 } == [1, 2])
  #expect(link.exchanges(.answered) == 2)
  #expect(link.metrics.value(MetricCatalog.linkExchangesInFlight) == 0)
  #expect(link.metrics.value(MetricCatalog.linkQueuedBytes) == 0)
}

/// An answer is given to its exchange's `answered` as the link reads it, before the exchange comes to it and before
/// the link reads its next message: an `ended` the gateway sent after it is told after it. An exchange that expires, is
/// abandoned or is refused is given none, nor is an answer that comes too late.
@Test(.timeLimit(.minutes(1))) func anAnswerIsGivenToItsExchangeBeforeTheLinkReadsOn() async throws {
  let events = Mutex<[String]>([])
  let link = try await TestLink(
    exchangeSeconds: 30, ended: { _, _, reason in events.withLock { $0.append("ended \(reason)") } })
  try await link.signIn()
  let record = { @Sendable (event: String) in events.withLock { $0.append(event) } }
  let answering = { @Sendable (reply: LinkReply) in record("answered \(reply.status)") }
  let answered = link.handle.exchange(request, answered: answering)
  answered.whenComplete { _ in record("came to it") }
  _ = try await link.next()
  try await link.send(.answer(requestID: 1, LinkReply(status: 204, body: Data())))
  try await link.send(.ended(requestID: 1, sessionID: Data(repeating: 7, count: 16), reason: "idle"))
  #expect(try await answered.get() == .answered(LinkReply(status: 204, body: Data())))
  #expect(events.withLock { $0 } == ["answered 204", "came to it", "ended idle"])

  events.withLock { $0 = [] }
  let expired = link.handle.exchange(request, answered: answering)
  _ = try await link.next()
  await link.advance(by: 30)
  #expect(try await expired.get() == .expired)
  try await link.send(.answer(requestID: 2, LinkReply(status: 204, body: Data())))
  let abandoned = link.handle.exchange(request, answered: answering)
  #expect(try await link.nextPastPings().requestID == 3)
  link.handle.close(.normal, reason: "replaced")
  #expect(try await link.closeCode() == 1000)
  #expect(try await abandoned.get() == .abandoned)
  let refused = link.handle.exchange(request, answered: answering)
  #expect(try await refused.get() == .refused)
  #expect(events.withLock { $0 }.isEmpty)
}

/// An answer of the other kind than its exchange breaks the link.
@Test(.timeLimit(.minutes(1))) func anAcceptForAFrameBreaksTheLink() async throws {
  let link = try await TestLink()
  try await link.signIn()
  let exchange = link.handle.exchange(request)
  _ = try await link.next()
  try await link.send(.accept(requestID: 1, LinkReply(status: 200, body: Data())))
  #expect(try await link.closeCode() == 1002)
  #expect(try await exchange.get() == .abandoned)
  #expect(link.exchanges(.abandoned) == 1)
}

/// At most `link_exchanges_in_flight` are in flight: one more is refused, unsent, its id untaken.
@Test(.timeLimit(.minutes(1))) func anExchangeOverTheCapIsRefused() async throws {
  let link = try await TestLink(exchangesInFlight: 2)
  try await link.signIn()
  _ = link.handle.exchange(request)
  _ = link.handle.exchange(request)
  let called = Mutex(false)
  let refused = link.handle.exchange(request) { _ in called.withLock { $0 = true } }
  #expect(try await refused.get() == .refused)
  #expect(!called.withLock { $0 })
  #expect(try await link.next().requestID == 1)
  #expect(try await link.next().requestID == 2)
  #expect(try await link.nothingWritten())
  #expect(link.exchanges(.refused) == 1)
  try await link.send(.answer(requestID: 1, LinkReply(status: 204, body: Data())))
  _ = link.handle.exchange(request)
  #expect(try await link.next().requestID == 3)
}

/// Past `link_queued_bytes` written and not yet sent, a new exchange is refused; once they are sent, one is taken.
@Test(.timeLimit(.minutes(1))) func anExchangePastTheQueuedBytesIsRefused() async throws {
  let encoded = Int64(try LinkMessage.frame(requestID: 1, Data([1, 2, 3])).encoded().count)
  let link = try await TestLink(exchangesInFlight: 8, queuedBytes: encoded * 2)
  try await link.signIn()
  try await link.channel.testingEventLoop.executeInContext { link.held.holding = true }
  _ = link.handle.exchange(request)
  _ = link.handle.exchange(request)
  #expect(try await link.handle.exchange(request).get() == .refused)
  #expect(link.metrics.value(MetricCatalog.linkQueuedBytes) == Double(encoded * 2))
  try await link.channel.testingEventLoop.executeInContext { link.held.release() }
  #expect(link.metrics.value(MetricCatalog.linkQueuedBytes) == 0)
  _ = link.handle.exchange(request)
  for id in [1, 2, 3] as [UInt64] { #expect(try await link.next().requestID == id) }
}

/// An exchange not answered within `link_exchange_seconds` comes to nothing; its answer, come too late, is counted and
/// ignored, as is one for an id never used.
@Test(.timeLimit(.minutes(1))) func anExchangeUnansweredInTimeComesToNothing() async throws {
  let link = try await TestLink(exchangeSeconds: 30)
  try await link.signIn()
  let exchange = link.handle.exchange(request)
  _ = try await link.next()
  await link.advance(by: 29)
  try await link.send(.ping(requestID: 1, .echo))
  #expect(link.exchanges(.timedOut) == nil)
  await link.advance(by: 1)
  #expect(try await exchange.get() == .expired)
  #expect(link.exchanges(.timedOut) == 1)
  #expect(link.metrics.value(MetricCatalog.linkExchangesInFlight) == 0)
  try await link.send(.answer(requestID: 1, LinkReply(status: 204, body: Data())))
  try await link.send(.answer(requestID: 99, LinkReply(status: 204, body: Data())))
  #expect(link.metrics.value(MetricCatalog.linkLateAnswersTotal) == 2)
  #expect(link.channel.isActive)
}

/// Nothing is sent as an exchange before the sign-in passes or once the link closes; exchanges in flight as it closes
/// come to nothing.
@Test(.timeLimit(.minutes(1))) func exchangesNeedAnOpenLink() async throws {
  let link = try await TestLink()
  #expect(try await link.handle.exchange(request).get() == .refused)
  try await link.signIn()
  let inFlight = link.handle.exchange(request)
  _ = try await link.next()
  link.handle.close(.normal, reason: "replaced")
  #expect(try await link.closeCode() == 1000)
  #expect(try await inFlight.get() == .abandoned)
  #expect(try await link.handle.exchange(request).get() == .refused)
  #expect(link.exchanges(.abandoned) == 1)
  #expect(link.exchanges(.refused) == 2)
  #expect(link.handle.isClosed)
  #expect(link.reports.closed == 1)
}
