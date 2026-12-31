import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation
import Logging
import NIOCore
import NIOWebSocket
import Synchronization

/// What a hello or a frame sent on a link came to.
enum LinkExchangeOutcome: Equatable, Sendable {
  /// The gateway's accept or answer.
  case answered(LinkReply)
  /// Not taken, and nothing of it written: the link was full or not open.
  case refused
  /// Written, and no answer came within `link_exchange_seconds` while the link stayed up.
  case expired
  /// Written, and the link closed or was replaced before an answer came.
  case abandoned
}

/// What the coordinator sends on a link as an exchange, which the gateway answers.
enum LinkRequest: Sendable {
  /// A routed `session-hello`, as received, with the origin it arrived on.
  case hello(origin: LinkOrigin, sessionHello: Data)
  /// A routed finish, frame or close, as received.
  case frame(Data)
}

/// What a link's sign-in came to (``GatewaySignIns``).
enum LinkSignInDecision: Sendable {
  /// Refused: answered with this reply, holding the Problem, then closed with ``LinkCloseCode/refused``.
  case refused(LinkReply)
  /// The link is held for `signer`, who serves until `lapsesIn` seconds have passed, when the link is checked again;
  /// nil when it serves with no limit.
  case held(signer: String, lapsesIn: Int64?)
  /// The link closed while its sign-in was checked, so it was not held.
  case abandoned
}

/// What a link needs of the coordinator: its limits, its sign-in, and where it reports.
struct LinkEnvironment: Sendable {
  /// Exchanges in flight at most: `link_exchanges_in_flight`.
  var exchangesInFlight: Int
  /// Bytes written and not yet sent at most, past which a new exchange is refused: `link_queued_bytes`.
  var queuedBytes: Int64
  /// How long after the upgrade the sign-in must have arrived: `link_sign_in_seconds`.
  var signInTime: TimeAmount
  /// How long an exchange waits for its answer: `link_exchange_seconds`.
  var exchangeTime: TimeAmount
  /// Silence after which the link sends a ping, and again each time this long passes with none heard.
  var pingAfter: TimeAmount = .seconds(Link.pingAfterSeconds)
  /// Silence after which the link is closed.
  var silenceLimit: TimeAmount = .seconds(Link.silenceLimitSeconds)
  /// Checks a sign-in and holds the link when it passes; run off the event loop.
  let signIn: @Sendable (_ object: Data, _ link: LinkHandle) async -> LinkSignInDecision
  /// Told once of each link closed, whatever closed it.
  let closed: @Sendable (LinkHandle) -> Void
  /// Called once the signer of a held link may have stopped serving, to check its link again.
  let servingLapsed: @Sendable () -> Void
  /// Told of each `ended` the gateway of a held link sends: the gateway, the session it names, and its reason.
  let ended: @Sendable (_ gateway: String, _ sessionID: SessionID, _ reason: String) -> Void
  let instruments: LinkInstruments

  /// The limits `settings` give, with the sign-in and reports as given.
  init(
    settings: LinkSettings, instruments: LinkInstruments,
    signIn: @escaping @Sendable (_ object: Data, _ link: LinkHandle) async -> LinkSignInDecision,
    closed: @escaping @Sendable (LinkHandle) -> Void, servingLapsed: @escaping @Sendable () -> Void,
    ended: @escaping @Sendable (_ gateway: String, _ sessionID: SessionID, _ reason: String) -> Void = {
      _, _, _ in
    }
  ) {
    exchangesInFlight = Int(settings.exchangesInFlight)
    queuedBytes = settings.queuedBytes
    signInTime = .seconds(settings.signInSeconds)
    exchangeTime = .seconds(settings.exchangeSeconds)
    self.signIn = signIn
    self.closed = closed
    self.servingLapsed = servingLapsed
    self.ended = ended
    self.instruments = instruments
  }
}

/// A link as the rest of the coordinator holds it: each call runs on the link's event loop.
final class LinkHandle: Sendable {
  /// Whether the link is held for its gateway, its sign-in passed, or has begun to close.
  private enum Standing { case unheld, held, closed }

  let eventLoop: any EventLoop
  private let connection: NIOLoopBoundBox<LinkConnection?>
  private let standing = Mutex(Standing.unheld)
  /// Counts an exchange refused once the connection has let the link go.
  private let instruments: LinkInstruments

  fileprivate init(eventLoop: any EventLoop, instruments: LinkInstruments) {
    self.eventLoop = eventLoop
    self.instruments = instruments
    connection = .makeEmptyBox(valueType: LinkConnection.self, eventLoop: eventLoop)
  }

  fileprivate func attach(_ link: LinkConnection?) { connection.value = link }

  /// Whether the link has begun to close: nothing more is sent on it.
  var isClosed: Bool { standing.withLock { $0 == .closed } }

  /// Marks the link held for its gateway, its sign-in passed, unless it has begun to close; from then on its sign-in's
  /// deadline no longer closes it.
  func takeHold() -> Bool {
    standing.withLock { standing in
      guard standing != .closed else { return false }
      standing = .held
      return true
    }
  }

  fileprivate func markClosed() { standing.withLock { $0 = .closed } }

  /// Marks the link closed for its sign-in's deadline, unless its sign-in has already held it.
  fileprivate func expire() -> Bool {
    standing.withLock { standing in
      guard standing != .held else { return false }
      standing = .closed
      return true
    }
  }

  /// Sends `request` as a new exchange and answers what it came to. `beforeWriting` is given its request id once the
  /// exchange is taken, before anything of it is written; it is not called for an exchange refused. `answered` is given
  /// the gateway's answer on the link's event loop as the link reads it, before the exchange comes to it and before the
  /// link reads anything after it; it is called for an answered exchange alone.
  func exchange(
    _ request: LinkRequest, beforeWriting: @escaping @Sendable (UInt64) -> Void = { _ in },
    answered: @escaping @Sendable (LinkReply) -> Void = { _ in }
  ) -> EventLoopFuture<LinkExchangeOutcome> {
    eventLoop.flatSubmit { [connection, eventLoop, instruments] in
      guard let link = connection.value else {
        instruments.exchangeEnded(.refused)
        return eventLoop.makeSucceededFuture(.refused)
      }
      return link.exchange(request, beforeWriting: beforeWriting, answered: answered)
    }
  }

  /// Tells the gateway its routed session `sessionID` ended, under the request id of the hello that opened it.
  func sendEnded(requestID: UInt64, sessionID: SessionID, reason: LinkEndReason) {
    eventLoop.execute { [connection] in
      connection.value?.send(
        .ended(requestID: requestID, sessionID: sessionID.bytes, reason: reason.rawValue))
    }
  }

  /// Closes the link with `code`, logging `reason`, and carrying `wireText` after the code in the close frame.
  func close(_ code: LinkCloseCode, reason: String, wireText: String = "") {
    eventLoop.execute { [connection] in connection.value?.close(code, reason: reason, wireText: wireText) }
  }

  /// Checks the link again once `seconds` have passed, nil for never: when its signer may no longer serve. One given
  /// before the sign-in's answer is sent counts once it is, when it is earlier than the sign-in's own.
  func serve(lapsingIn seconds: Int64?) {
    eventLoop.execute { [connection] in connection.value?.serve(lapsingIn: seconds) }
  }

  fileprivate func decided(_ decision: LinkSignInDecision) {
    eventLoop.execute { [connection] in connection.value?.decided(decision) }
  }
}

/// One gateway link, from its upgrade to its close (docs/spec/link.md): the coordinator's side, the listener. It reads
/// the gateway's WebSocket messages, each one link message, and writes its own; it waits for the sign-in, then keeps
/// the link alive and its exchanges within their limits.
///
/// - **Messages.** Every message is binary and is one link message, its fragments reassembled within
///   ``LinkMessage/maximumCount``: past it the link closes with `1009`, and a frame over it is refused by its length
///   before it is read. A text message closes it with `1003`; a frame that breaks the framing, unmasked, with a
///   reserved bit or out of order, or a message that does not decode, or of a kind, or an `ended` of a reason, the
///   gateway does not send, with `1002`.
/// - **The sign-in.** The first message must be the sign-in, no longer than ``GatewaySignIn/maximumCount`` can make it
///   or the link closes with `1009`, and the link sends nothing until it passes, not even a pong. A sign-in refused is
///   answered with its Problem and the link closed with `1008`, as is a link that has sent none within
///   `link_sign_in_seconds` of the upgrade, or whose sign-in is not decided within as long again of its arrival; any
///   message while it is checked closes the link with `1002`.
/// - **Keeping alive.** Once signed in, a ping goes out each time 20 s pass with no message from the gateway, and 60 s
///   with none closes the link with `1000`. A ping the gateway asks is echoed, as is a WebSocket ping with a pong.
/// - **Backpressure.** While the connection takes no more writes, the link reads nothing more from it, and holds only
///   the latest WebSocket ping and `ping` asked to answer once it does (RFC 6455 §5.5.3): a gateway that does not read
///   what it is sent cannot make the link queue without bound.
/// - **Ends.** An `ended` from the gateway is passed on with the gateway's id, to end that gateway's session it names.
/// - **Exchanges.** Each hello and frame is an exchange of its own request id, from 1 up, never reused. At most
///   `link_exchanges_in_flight` are in flight, and none is taken past `link_queued_bytes` written and not yet sent;
///   one refused comes to ``LinkExchangeOutcome/refused``, one unanswered within `link_exchange_seconds` to
///   ``LinkExchangeOutcome/expired``, and one in flight as the link closes to ``LinkExchangeOutcome/abandoned``. An
///   answer is acted on as it is read, before the link reads its next message, so what the gateway sent after it,
///   such as the `ended` of its session, finds it acted on. An answer for no exchange in flight, as one that came too
///   late, is counted and ignored.
///
/// Nothing on the link is authority: each routed message on it authenticates itself, and it acts on nothing else.
final class LinkConnection: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = WebSocketFrame
  typealias OutboundOut = WebSocketFrame

  private enum Phase {
    case awaitingSignIn
    case checkingSignIn
    case open(signer: String)
    case closing
  }

  private struct Exchange {
    let kind: LinkMessageKind
    let promise: EventLoopPromise<LinkExchangeOutcome>
    let timeout: Scheduled<Void>
    let answered: (LinkReply) -> Void
  }

  let handle: LinkHandle
  private let environment: LinkEnvironment
  private var context: ChannelHandlerContext?
  private var phase = Phase.awaitingSignIn
  private var signInDeadline: Scheduled<Void>?
  private var silence: Scheduled<Void>?
  private var lapse: Scheduled<Void>?
  /// The earliest lapse a check of the link gave while its sign-in was still being answered, `distantFuture` for
  /// none: the link is held from before its answer is sent, so it can be checked again in between.
  private var checkedLapse: NIODeadline?
  /// When the last message from the gateway arrived, and when the last ping asked of it went out.
  private var lastHeard = NIODeadline.uptimeNanoseconds(0)
  private var lastAsk: NIODeadline?
  /// The fragments of the message being reassembled.
  private var message: ByteBuffer?
  private var exchanges: [UInt64: Exchange] = [:]
  private var lastRequestID: UInt64 = 0
  private var lastPingID: UInt64 = 0
  /// Bytes written and not yet sent.
  private var queued: Int64 = 0
  /// The latest WebSocket ping's payload and `ping` asked, held unanswered while the connection takes no writes.
  private var unansweredPing: ByteBuffer?
  private var unansweredAsk: UInt64?

  init(environment: LinkEnvironment, eventLoop: any EventLoop) {
    self.environment = environment
    handle = LinkHandle(eventLoop: eventLoop, instruments: environment.instruments)
  }

  private var signer: String? {
    guard case .open(let signer) = phase else { return nil }
    return signer
  }

  private var isClosing: Bool {
    guard case .closing = phase else { return false }
    return true
  }

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
    handle.attach(self)
    lastHeard = context.eventLoop.now
    armSignInDeadline(context)
  }

  /// Closes the link with `1008` once `link_sign_in_seconds` pass from now, unless its sign-in is decided first.
  private func armSignInDeadline(_ context: ChannelHandlerContext) {
    signInDeadline?.cancel()
    signInDeadline = context.eventLoop.assumeIsolated().scheduleTask(in: environment.signInTime) {
      self.signInDeadline = nil
      // A sign-in held for its gateway is decided already; its decision is on its way.
      guard self.handle.expire() else { return }
      self.close(.refused, reason: "sign_in_deadline")
    }
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    ended()
    handle.attach(nil)
    self.context = nil
  }

  func channelInactive(context: ChannelHandlerContext) {
    if !isClosing { environment.instruments.closed(code: nil, reason: "dropped", signer: signer) }
    ended()
    context.fireChannelInactive()
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    switch event {
    case is ChannelShouldQuiesceEvent: close(.normal, reason: "shutdown")
    // The listener lets a peer shut only its write side; a gateway that does has left the link.
    case ChannelEvent.inputClosed:
      if !isClosing { environment.instruments.closed(code: nil, reason: "dropped", signer: signer) }
      ended()
      context.close(promise: nil)
    default: context.fireUserInboundEventTriggered(event)
    }
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    switch error {
    case NIOWebSocketError.invalidFrameLength: close(.tooLarge, reason: "too_large")
    case is NIOWebSocketError: close(.protocolError, reason: "protocol_error")
    default:
      if !isClosing { environment.instruments.closed(code: nil, reason: "error", signer: signer) }
      ended()
      context.close(promise: nil)
    }
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !isClosing else { return }
    let frame = unwrapInboundIn(data)
    // A gateway masks every frame it sends, and the link negotiates no extension.
    guard frame.maskKey != nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
      return close(.protocolError, reason: "protocol_error")
    }
    switch frame.opcode {
    case .connectionClose: peerClosed(frame)
    // Before its sign-in passes the link sends nothing, so a peer never signed in cannot make it write.
    case .ping: if signer != nil { answerPing(frame.unmaskedData) }
    case .pong: break
    case .text: close(.textMessage, reason: "text_message")
    case .binary where message == nil:
      message = frame.unmaskedData
      fragmentArrived(fin: frame.fin)
    case .continuation where message != nil:
      var fragment = frame.unmaskedData
      message?.writeBuffer(&fragment)
      fragmentArrived(fin: frame.fin)
    default: close(.protocolError, reason: "protocol_error")
    }
  }

  private func fragmentArrived(fin: Bool) {
    // Until its sign-in passes, the only message a link takes is the sign-in.
    let limit =
      signer == nil ? LinkMessage.headerCount + GatewaySignIn.maximumCount : LinkMessage.maximumCount
    guard let bytes = message, bytes.readableBytes <= limit else {
      return close(.tooLarge, reason: "too_large")
    }
    guard fin else { return }
    message = nil
    received(Data(bytes.readableBytesView))
  }

  /// One whole message from the gateway.
  private func received(_ data: Data) {
    lastHeard = context?.eventLoop.now ?? lastHeard
    let decoded: LinkMessage
    do {
      decoded = try LinkMessage(decoding: data, sentBy: .dialer)
    } catch {
      // A hello's origin is refused in its accept, but only the coordinator sends hellos: from the gateway, any
      // refusal breaks the framing.
      let code: LinkCloseCode = if case .close(let code) = error.outcome { code } else { .protocolError }
      return close(code, reason: code == .tooLarge ? "too_large" : "protocol_error")
    }
    switch (phase, decoded) {
    case (.awaitingSignIn, .signIn(let object)):
      phase = .checkingSignIn
      // As long again for its check, so one that never ends cannot hold the link open.
      if let context { armSignInDeadline(context) }
      let handle = handle
      let signIn = environment.signIn
      Task { handle.decided(await signIn(object, handle)) }
    case (.open, .accept(let id, let reply)): settle(id, .hello, reply)
    case (.open, .answer(let id, let reply)): settle(id, .frame, reply)
    case (.open, .ping(let id, .ask)): answerAsk(id)
    // Matched by its session id alone, never its request id (docs/spec/link.md, "`ended`"); the codec holds the id to
    // its length.
    case (.open(let signer), .ended(_, let sessionID, let reason))
    where LinkEndReason.mayBeSent(reason, by: .dialer):
      if let id = SessionID(bytes: sessionID) { environment.ended(signer, id, reason) }
    case (.open, .ping(_, .echo)): break
    default: close(.protocolError, reason: "protocol_error")
    }
  }

  fileprivate func decided(_ decision: LinkSignInDecision) {
    guard case .checkingSignIn = phase else { return }
    signInDeadline?.cancel()
    signInDeadline = nil
    switch decision {
    case .refused(let reply):
      send(.signInAnswer(reply))
      close(.refused, reason: "sign_in_refused")
    // Only a link already closing is abandoned, and the guard above has left it.
    case .abandoned: break
    case .held(let signer, let lapsesIn):
      phase = .open(signer: signer)
      send(.signInAnswer(LinkReply(status: 200, body: Data())))
      lastHeard = context?.eventLoop.now ?? lastHeard
      lookForSilence()
      let given = Self.deadline(lapsingIn: lapsesIn, from: context?.eventLoop.now ?? lastHeard)
      serve(until: min(given, checkedLapse ?? given))
      checkedLapse = nil
    }
  }

  // MARK: Exchanges

  fileprivate func exchange(
    _ request: LinkRequest, beforeWriting: (UInt64) -> Void, answered: @escaping (LinkReply) -> Void
  ) -> EventLoopFuture<LinkExchangeOutcome> {
    guard let context, case .open = phase, exchanges.count < environment.exchangesInFlight else {
      return refused()
    }
    let id = lastRequestID + 1
    let message: LinkMessage =
      switch request {
      case .hello(let origin, let sessionHello):
        .hello(requestID: id, origin: origin, sessionHello: sessionHello)
      case .frame(let frame): .frame(requestID: id, frame)
      }
    guard let bytes = try? message.encoded(), queued + Int64(bytes.count) <= environment.queuedBytes else {
      return refused()
    }
    lastRequestID = id
    beforeWriting(id)
    let promise = context.eventLoop.makePromise(of: LinkExchangeOutcome.self)
    let timeout = context.eventLoop.assumeIsolated().scheduleTask(in: environment.exchangeTime) {
      guard let exchange = self.exchanges.removeValue(forKey: id) else { return }
      self.environment.instruments.exchangesInFlight(by: -1)
      self.environment.instruments.exchangeEnded(.timedOut)
      exchange.promise.succeed(.expired)
    }
    exchanges[id] = Exchange(kind: message.kind, promise: promise, timeout: timeout, answered: answered)
    environment.instruments.exchangesInFlight(by: 1)
    write(bytes)
    return promise.futureResult
  }

  private func refused() -> EventLoopFuture<LinkExchangeOutcome> {
    environment.instruments.exchangeEnded(.refused)
    return handle.eventLoop.makeSucceededFuture(.refused)
  }

  /// Answers the exchange `id` names with `reply`, when it is in flight, giving it to the exchange's `answered` first;
  /// an answer of the other kind breaks the link.
  private func settle(_ id: UInt64, _ kind: LinkMessageKind, _ reply: LinkReply) {
    guard let exchange = exchanges[id] else {
      environment.instruments.lateAnswer()
      return
    }
    guard exchange.kind == kind else { return close(.protocolError, reason: "protocol_error") }
    exchanges[id] = nil
    exchange.timeout.cancel()
    environment.instruments.exchangesInFlight(by: -1)
    environment.instruments.exchangeEnded(.answered)
    exchange.answered(reply)
    exchange.promise.succeed(.answered(reply))
  }

  // MARK: Keeping alive

  private func lookForSilence() {
    guard let context else { return }
    let pingDue = max(lastHeard, lastAsk ?? lastHeard) + environment.pingAfter
    silence = context.eventLoop.assumeIsolated().scheduleTask(
      deadline: min(lastHeard + environment.silenceLimit, pingDue)
    ) {
      self.silence = nil
      self.lookedForSilence()
    }
  }

  private func lookedForSilence() {
    guard let now = context?.eventLoop.now, case .open = phase else { return }
    if now >= lastHeard + environment.silenceLimit { return close(.normal, reason: "silent") }
    if now >= max(lastHeard, lastAsk ?? lastHeard) + environment.pingAfter {
      lastPingID += 1
      lastAsk = now
      send(.ping(requestID: lastPingID, .ask))
    }
    lookForSilence()
  }

  fileprivate func serve(lapsingIn seconds: Int64?) {
    guard let context else { return }
    let until = Self.deadline(lapsingIn: seconds, from: context.eventLoop.now)
    switch phase {
    // Kept until the answer is sent, as the sign-in's own lapse may be an older roster's.
    case .checkingSignIn: checkedLapse = min(checkedLapse ?? until, until)
    case .open: serve(until: until)
    case .awaitingSignIn, .closing: break
    }
  }

  /// Checks the link again at `deadline`, never for `distantFuture`, in place of any check due before.
  private func serve(until deadline: NIODeadline) {
    lapse?.cancel()
    lapse = nil
    guard let context, deadline != .distantFuture else { return }
    let lapsed = environment.servingLapsed
    lapse = context.eventLoop.assumeIsolated().scheduleTask(deadline: deadline) {
      self.lapse = nil
      lapsed()
    }
  }

  private static func deadline(lapsingIn seconds: Int64?, from now: NIODeadline) -> NIODeadline {
    seconds.map { now + .seconds(max($0, 0)) } ?? .distantFuture
  }

  // MARK: Writing

  func channelWritabilityChanged(context: ChannelHandlerContext) {
    let writable = context.channel.isWritable
    // A gateway that does not read what the link writes is not read either. Setting it fails only on a channel
    // already closed.
    try? context.channel.syncOptions?.setOption(ChannelOptions.autoRead, value: writable)
    if writable {
      if let ping = unansweredPing { answerPing(ping) }
      if let id = unansweredAsk { answerAsk(id) }
    }
    context.fireChannelWritabilityChanged()
  }

  /// Answers a WebSocket ping with a pong of its payload, or holds it as the latest unanswered while the connection
  /// takes no writes.
  private func answerPing(_ payload: ByteBuffer) {
    guard context?.channel.isWritable == true else {
      unansweredPing = payload
      return
    }
    unansweredPing = nil
    write(.pong, payload)
  }

  /// Echoes the `ping` asked as `id`, or holds it as the latest unanswered while the connection takes no writes.
  private func answerAsk(_ id: UInt64) {
    guard context?.channel.isWritable == true else {
      unansweredAsk = id
      return
    }
    unansweredAsk = nil
    send(.ping(requestID: id, .echo))
  }

  /// Writes `message`, whatever the limits: a reply, a ping or an `ended`.
  fileprivate func send(_ message: LinkMessage) {
    guard !isClosing, let bytes = try? message.encoded() else { return }
    write(bytes)
  }

  /// Writes one link message, or a pong, counted as queued until it is sent.
  private func write(_ bytes: Data) {
    guard let context else { return }
    write(.binary, context.channel.allocator.buffer(bytes: bytes))
  }

  private func write(_ opcode: WebSocketOpcode, _ data: ByteBuffer) {
    guard let context else { return }
    let count = Int64(data.readableBytes)
    queued += count
    environment.instruments.queuedBytes(by: count)
    let written = context.eventLoop.makePromise(of: Void.self)
    written.futureResult.assumeIsolated().whenComplete { _ in
      self.queued -= count
      self.environment.instruments.queuedBytes(by: -count)
    }
    let frame = WebSocketFrame(fin: true, opcode: opcode, data: data)
    context.writeAndFlush(wrapOutboundOut(frame), promise: written)
  }

  // MARK: Closing

  /// Closes the link with `code`, counted and logged with `reason`, then the connection once the close is sent. The
  /// close frame carries `wireText` after the code: none unless a dialer is to be told why.
  fileprivate func close(_ code: LinkCloseCode, reason: String, wireText: String = "") {
    guard let context, !isClosing else { return }
    environment.instruments.closed(code: code, reason: reason, signer: signer)
    ended()
    var data = context.channel.allocator.buffer(capacity: 2 + wireText.utf8.count)
    data.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(code.rawValue)))
    data.writeString(wireText)
    let written = context.eventLoop.makePromise(of: Void.self)
    written.futureResult.assumeIsolated().whenComplete { _ in context.close(promise: nil) }
    context.writeAndFlush(
      wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: data)), promise: written)
  }

  /// The gateway closed the link: its close is answered with the same code, as WebSocket asks, and not counted. A
  /// close with a code no endpoint may send, or too short to hold one, breaks the framing, and is answered `1002`.
  private func peerClosed(_ frame: WebSocketFrame) {
    guard let context else { return }
    var data = frame.unmaskedData
    let carried = data.readableBytes > 0
    let code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    let echoed = code.flatMap { LinkCloseCode.mayBeSent($0) ? $0 : nil }
    let refused = carried && echoed == nil
    environment.instruments.closed(
      code: refused ? .protocolError : nil, reason: "peer_closed", signer: signer,
      peerCode: code.map { "\($0)" })
    ended()
    var echo = context.channel.allocator.buffer(capacity: 2)
    if carried {
      let answered = echoed ?? LinkCloseCode.protocolError.rawValue
      echo.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(answered)))
    }
    let written = context.eventLoop.makePromise(of: Void.self)
    written.futureResult.assumeIsolated().whenComplete { _ in context.close(promise: nil) }
    context.writeAndFlush(
      wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: echo)), promise: written)
  }

  /// Ends the link, once: no timer runs on, every exchange in flight comes to nothing, and the link is let go.
  private func ended() {
    guard !isClosing else { return }
    phase = .closing
    for timer in [signInDeadline, silence, lapse] { timer?.cancel() }
    signInDeadline = nil
    silence = nil
    lapse = nil
    message = nil
    unansweredPing = nil
    unansweredAsk = nil
    let abandoned = exchanges.values
    exchanges = [:]
    environment.instruments.exchangesInFlight(by: -Int64(abandoned.count))
    for exchange in abandoned {
      exchange.timeout.cancel()
      environment.instruments.exchangeEnded(.abandoned)
      exchange.promise.succeed(.abandoned)
    }
    handle.markClosed()
    environment.closed(handle)
  }
}

/// The gateway links' metrics and close lines, summed over every link the coordinator holds.
final class LinkInstruments: Sendable {
  /// Seconds between two `gateway_link_closed` lines of one reason for links never signed in; those between are
  /// counted.
  static let logWindowSeconds: Int64 = 60

  private struct State {
    var inFlight: Int64 = 0
    var queued: Int64 = 0
    var window = EventWindow(seconds: LinkInstruments.logWindowSeconds)
  }

  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let state = Mutex(State())

  /// - Parameter clock: wall time for the log's window.
  init(metrics: MetricRegistry, clock: any WallClock, logger: Logger) {
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
  }

  func exchangesInFlight(by delta: Int64) {
    guard delta != 0 else { return }
    state.withLock { state in
      state.inFlight += delta
      metrics.set(MetricCatalog.linkExchangesInFlight, to: Double(state.inFlight))
    }
  }

  func queuedBytes(by delta: Int64) {
    state.withLock { state in
      state.queued += delta
      metrics.set(MetricCatalog.linkQueuedBytes, to: Double(state.queued))
    }
  }

  func exchangeEnded(_ result: LinkExchangeResult) {
    metrics.increment(MetricCatalog.linkExchangesTotal, labels: [LabelValue(result)])
  }

  func lateAnswer() { metrics.increment(MetricCatalog.linkLateAnswersTotal) }

  /// A link closed for `reason`: with `code` when the coordinator closed it, counted then. A link signed in is logged
  /// each time; one never signed in, which anyone can open, at most once per window for each reason.
  func closed(code: LinkCloseCode?, reason: String, signer: String?, peerCode: String? = nil) {
    if let code {
      metrics.increment(MetricCatalog.gatewayLinkClosesTotal, labels: [LabelValue(LinkCloseLabel(code))])
    }
    var metadata: Logger.Metadata = [
      "reason": "\(reason)", "code": "\(code.map { "\($0.rawValue)" } ?? "none")",
    ]
    if let peerCode { metadata["peer_code"] = "\(peerCode)" }
    if let signer {
      metadata["node_id"] = "\(signer)"
    } else {
      let now = wholeSeconds(clock.now())
      guard let suppressed = state.withLock({ $0.window.admit(reason, at: now) }) else { return }
      metadata["suppressed"] = "\(suppressed)"
    }
    logger.info("gateway_link_closed", metadata: metadata)
  }
}

extension LinkCloseLabel {
  init(_ code: LinkCloseCode) {
    switch code {
    case .normal: self = .normal
    case .protocolError: self = .protocolError
    case .textMessage: self = .textMessage
    case .refused: self = .refused
    case .tooLarge: self = .tooLarge
    }
  }
}
