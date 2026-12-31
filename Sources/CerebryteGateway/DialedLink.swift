import CerebryteAPI
import CerebryteMetrics
import CerebryteProtocol
import Foundation
import NIOCore
import NIOWebSocket

/// How one dialed link ended: whether its sign-in passed or was refused, who closed it and with what, and how many
/// sessions ended with it.
struct LinkEnd: Equatable, Sendable {
  /// Who closed the link, and how.
  enum Close: Equatable, Sendable {
    /// The gateway closed it with `code`, for `reason`, a log token.
    case dialer(LinkCloseCode, reason: String)
    /// The coordinator closed it with `code`, nil for a close that carried none, and the gateway answered with
    /// `answered`: the same code, `1002` for one no endpoint may send, or nil for none. `replaced` when it closed
    /// with the reason text a newer sign-in's replacing gives (docs/spec/link.md, "Transport").
    case listener(code: UInt16?, answered: UInt16?, replaced: Bool)
    /// The connection ended without a close, or failed.
    case dropped
  }

  var signedIn = false
  /// The refusal the sign-in was answered with.
  var refusal: SignInRefusal?
  var close = Close.dropped
  /// Sessions with an exchange read on the link and its answer not written whole, which ended with it.
  var sessionsEnded = 0
}

/// The coordinator's refusal of a sign-in: its status, and its Problem's reason, nil when its body is no Problem with
/// a token for its reason.
struct SignInRefusal: Equatable, Sendable {
  let status: UInt16
  let reason: String?

  init(_ reply: LinkReply) {
    status = reply.status
    let problem = try? JSONDecoder().decode(Components.Schemas.Problem.self, from: reply.body)
    reason = problem.flatMap { Token.isValid($0.reason) ? $0.reason : nil }
  }
}

/// The fixed times of a dialed link (docs/spec/link.md, "Transport"), none a setting.
struct DialedLinkTimings: Sendable {
  /// How long the sign-in's answer is waited for: the sign-in is decided within `link_sign_in_seconds` (at most 60) of
  /// its arrival, which follows the upgrade at once.
  var answerWait: TimeAmount = .seconds(75)
  /// How long the coordinator's close is waited for after it refused the sign-in.
  var refusalWait: TimeAmount = .seconds(2)
  /// How long a close may wait to be written before the connection is closed without it, as one written to a
  /// coordinator that reads nothing would wait for good.
  var closeWait: TimeAmount = .seconds(5)
  var pingAfter: TimeAmount = .seconds(Link.pingAfterSeconds)
  var silenceLimit: TimeAmount = .seconds(Link.silenceLimitSeconds)
}

/// What a dialed link needs: its sign-in, the exchanges it carries once signed in, its times, and its points of
/// interleaving.
struct DialedLinkEnvironment: Sendable {
  /// The sign-in, as signed for this link alone.
  let signIn: Data
  let exchanges: RoutedExchanges
  let metrics: MetricRegistry
  /// Told once, on the link's event loop, as the sign-in passes.
  let signedIn: @Sendable () -> Void
  var timings = DialedLinkTimings()
  var interleaving = DialedLink.Interleaving()
}

/// A dialed link as the dialer holds it: each call runs on the link's event loop.
final class DialedLinkHandle: Sendable {
  let eventLoop: any EventLoop
  /// How the link ended, once it has, its sessions owed an answer ended first.
  let ended: EventLoopFuture<LinkEnd>
  private let link: NIOLoopBoundBox<DialedLink?>

  fileprivate init(eventLoop: any EventLoop, ended: EventLoopFuture<LinkEnd>) {
    self.eventLoop = eventLoop
    self.ended = ended
    link = .makeEmptyBox(valueType: DialedLink.self, eventLoop: eventLoop)
  }

  fileprivate func attach(_ link: DialedLink?) { self.link.value = link }

  /// Sends the sign-in, once the connection is upgraded and takes the link's writes.
  func start() {
    eventLoop.execute { [link] in link.value?.signIn() }
  }

  /// Closes the link with `code`, logging `reason`; one closing already is no matter.
  func close(_ code: LinkCloseCode, reason: String) {
    eventLoop.execute { [link] in link.value?.close(code, reason: reason) }
  }

  fileprivate func write(_ message: LinkMessage, written: @escaping @Sendable (Bool) -> Void) {
    eventLoop.execute { [link] in
      guard let link = link.value else { return written(false) }
      link.reply(message, written: written)
    }
  }
}

/// Writes what the gateway's exchanges send on one dialed link, in the order given.
private struct DialedLinkWriter: RoutedLinkWriter {
  let handle: DialedLinkHandle

  func write(_ message: LinkMessage, written: @escaping @Sendable (Bool) -> Void) {
    handle.write(message, written: written)
  }
}

/// One link the gateway dialed, from its upgrade to its close (docs/spec/link.md): the gateway's side, the dialer. It
/// signs in, then carries the gateway's routed sessions through ``RoutedExchanges``.
///
/// - **Messages.** Every message is binary and is one link message, its fragments reassembled: past
///   ``LinkMessage/maximumCount``, or before the sign-in passes past what a sign-in's answer can be, the link closes
///   with `1009`. A text message closes it with `1003`; a frame that breaks the framing, masked, with a reserved bit
///   or out of order, a message that does not decode, a kind the coordinator does not send, an `ended` of a reason
///   only the gateway sends, or a hello or frame whose request id does not increase, with `1002`. A hello whose origin
///   byte is neither origin is answered 400 `invalid_body`, and the link stays open.
/// - **The sign-in.** The sign-in is the first message, and the link sends nothing else, not even a pong, until its
///   answer comes, waited for 75 s: no answer closes the link with `1000`. Until then the only message the link takes
///   is the answer, and only once the sign-in is sent: one before it closes the link with `1002`. A refusal is kept for the dialer, and the coordinator's `1008` waited for 2 s, past which the link
///   closes with `1000`.
/// - **Keeping alive.** Once signed in, a ping is asked each time 20 s pass with no message from the coordinator, and
///   60 s with none closes the link with `1000`. A ping the coordinator asks is echoed, a WebSocket ping with a pong.
/// - **Backpressure.** The link reads on while the connection takes no more writes, so two large writes in opposite
///   directions never wait on each other: it asks no ping meanwhile, and holds only the latest WebSocket ping and
///   `ping` asked to answer once it can write. What else it writes is bounded by the exchanges: their answers, the
///   answers given at once, and one `ended` for each session.
/// - **Closing.** A close the coordinator sends is answered with its code, or `1002` for one no endpoint may send. A
///   close is written before the connection is closed, or within 5 s without it.
/// - **Ending.** However it ends, the link ends once: every session it owed an answer ends, `link_closed`, through
///   ``RoutedExchanges/Link/end()``, and only then is ``DialedLinkHandle/ended`` told how it ended.
final class DialedLink: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = WebSocketFrame
  typealias OutboundOut = WebSocketFrame

  /// The most a message may be before the sign-in passes: the header and a status, then a Problem.
  static let answerMaximumCount = LinkMessage.headerCount + 2 + (64 << 10)

  /// Points where a test runs something of its own, to fix the order of what would otherwise race or to do what a
  /// fault would; nothing outside the tests sets one.
  struct Interleaving: Sendable {
    /// Closes the connection, given the close, once the link's close is written or waited for: a test may hold it.
    var closingConnection: @Sendable (_ close: @escaping @Sendable () -> Void) -> Void = { $0() }
    /// Given the link's connection once the link is added to it: a test may close it later, as a network drop would.
    var added: @Sendable (any Channel) -> Void = { _ in }
    /// What is written in place of each message the exchanges give the link, given only those written while the link
    /// is open, in the order they are written: a test may alter one, as a defect would, or record them.
    var replying: @Sendable (LinkMessage) -> LinkMessage = { $0 }
  }

  /// Adds a link of `environment` to `channel`, and answers its handle. A link that cannot be added, as to a
  /// connection closed meanwhile, fails its ``DialedLinkHandle/ended``, which nothing else would complete.
  static func add(_ environment: DialedLinkEnvironment, to channel: any Channel) throws -> DialedLinkHandle {
    let link = DialedLink(environment: environment, eventLoop: channel.eventLoop)
    do {
      try channel.pipeline.syncOperations.addHandler(link)
    } catch {
      link.ended.fail(error)
      throw error
    }
    environment.interleaving.added(channel)
    return link.handle
  }

  private enum Phase {
    case signingIn
    /// The sign-in was refused: the coordinator's close is waited for.
    case refused
    case open(RoutedExchanges.Link)
    case closing
  }

  let handle: DialedLinkHandle
  private let environment: DialedLinkEnvironment
  private let ended: EventLoopPromise<LinkEnd>
  private var context: ChannelHandlerContext?
  private var phase = Phase.signingIn
  private var end = LinkEnd()
  private var signInSent = false
  /// The wait for the sign-in's answer, or for the close after its refusal.
  private var answerWait: Scheduled<Void>?
  private var silence: Scheduled<Void>?
  private var closeWait: Scheduled<Void>?
  /// When the last message from the coordinator arrived, and when the last ping asked of it was due.
  private var lastHeard = NIODeadline.uptimeNanoseconds(0)
  private var lastAsk: NIODeadline?
  /// The fragments of the message being reassembled.
  private var message: ByteBuffer?
  private var lastPingID: UInt64 = 0
  /// The latest WebSocket ping's payload and `ping` asked, held unanswered while the connection takes no writes.
  private var unansweredPing: ByteBuffer?
  private var unansweredAsk: UInt64?

  init(environment: DialedLinkEnvironment, eventLoop: any EventLoop) {
    self.environment = environment
    ended = eventLoop.makePromise(of: LinkEnd.self)
    handle = DialedLinkHandle(eventLoop: eventLoop, ended: ended.futureResult)
  }

  private var isClosing: Bool {
    guard case .closing = phase else { return false }
    return true
  }

  private var link: RoutedExchanges.Link? {
    guard case .open(let link) = phase else { return nil }
    return link
  }

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
    handle.attach(self)
  }

  /// Sends the sign-in, once, and waits for its answer.
  fileprivate func signIn() {
    guard let context, !signInSent, case .signingIn = phase else { return }
    signInSent = true
    send(.signIn(environment.signIn))
    answerWait = context.eventLoop.assumeIsolated().scheduleTask(in: environment.timings.answerWait) {
      self.answerWait = nil
      self.close(.normal, reason: "sign_in_unanswered")
    }
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    finish()
    closeWait?.cancel()
    closeWait = nil
    handle.attach(nil)
    self.context = nil
  }

  func channelInactive(context: ChannelHandlerContext) {
    finish()
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    switch error {
    case NIOWebSocketError.invalidFrameLength: close(.tooLarge, reason: "too_large")
    case is NIOWebSocketError: close(.protocolError, reason: "protocol_error")
    default:
      finish()
      context.close(promise: nil)
    }
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !isClosing else { return }
    let frame = unwrapInboundIn(data)
    // A coordinator never masks a frame it sends, and the link negotiates no extension.
    guard frame.maskKey == nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
      return close(.protocolError, reason: "protocol_error")
    }
    switch frame.opcode {
    case .connectionClose: peerClosed(frame)
    // Before its sign-in passes the link sends nothing but the sign-in.
    case .ping: if link != nil { answerPing(frame.data) }
    case .pong: break
    case .text: close(.textMessage, reason: "text_message")
    case .binary where message == nil:
      message = frame.data
      fragmentArrived(fin: frame.fin)
    case .continuation where message != nil:
      var fragment = frame.data
      message?.writeBuffer(&fragment)
      fragmentArrived(fin: frame.fin)
    default: close(.protocolError, reason: "protocol_error")
    }
  }

  private func fragmentArrived(fin: Bool) {
    let limit = link == nil ? Self.answerMaximumCount : LinkMessage.maximumCount
    guard let bytes = message, bytes.readableBytes <= limit else {
      return close(.tooLarge, reason: "too_large")
    }
    guard fin else { return }
    message = nil
    received(Data(bytes.readableBytesView))
  }

  /// One whole message from the coordinator.
  private func received(_ data: Data) {
    lastHeard = context?.eventLoop.now ?? lastHeard
    let decoded: LinkMessage
    do {
      decoded = try LinkMessage(decoding: data, sentBy: .listener)
    } catch {
      switch error.outcome {
      case .close(let code): close(code, reason: code == .tooLarge ? "too_large" : "protocol_error")
      case .refusedInAccept(let requestID, _, _):
        guard let link else { return close(.protocolError, reason: "protocol_error") }
        act(on: link.helloOfUnknownOrigin(requestID: requestID))
      }
      return
    }
    switch (phase, decoded) {
    // An answer before the sign-in was sent, as one sent right behind the `101`, answers nothing.
    case (.signingIn, .signInAnswer(let reply)) where signInSent: answered(reply)
    case (.open(let link), .hello(let id, let origin, let sessionHello)):
      act(on: link.hello(requestID: id, origin: origin, sessionHello: sessionHello))
    case (.open(let link), .frame(let id, let frame)): act(on: link.frame(requestID: id, frame))
    // Matched by its session id alone (docs/spec/link.md, "`ended`"); the exchanges refuse a reason from the wrong side.
    case (.open(let link), .ended(_, let sessionID, let reason)):
      act(on: link.ended(sessionID: sessionID, reason: reason))
    case (.open, .ping(let id, .ask)): answerAsk(id)
    case (.open, .ping(_, .echo)): break
    // Refused: only the coordinator's close is waited for.
    case (.refused, _): break
    default: close(.protocolError, reason: "protocol_error")
    }
  }

  /// The sign-in's answer: the link is open and carries the exchanges, or the refusal is kept.
  private func answered(_ reply: LinkReply) {
    answerWait?.cancel()
    answerWait = nil
    guard let context, reply.status == 200 else {
      end.refusal = SignInRefusal(reply)
      phase = .refused
      answerWait = context?.eventLoop.assumeIsolated().scheduleTask(in: environment.timings.refusalWait) {
        self.answerWait = nil
        self.close(.normal, reason: "sign_in_refused")
      }
      return
    }
    phase = .open(environment.exchanges.open(DialedLinkWriter(handle: handle)))
    end.signedIn = true
    lastHeard = context.eventLoop.now
    lookForSilence()
    environment.signedIn()
  }

  /// Closes the link when what the exchanges took of a message says to.
  private func act(on read: RoutedRead) {
    guard case .close(let reason) = read else { return }
    close(reason.code, reason: reason == .answersUnwritten ? "answers_unwritten" : "protocol_error")
  }

  // MARK: Keeping alive

  private func lookForSilence() {
    guard let context else { return }
    let pingDue = max(lastHeard, lastAsk ?? lastHeard) + environment.timings.pingAfter
    silence = context.eventLoop.assumeIsolated().scheduleTask(
      deadline: min(lastHeard + environment.timings.silenceLimit, pingDue)
    ) {
      self.silence = nil
      self.lookedForSilence()
    }
  }

  private func lookedForSilence() {
    guard let context, link != nil else { return }
    let now = context.eventLoop.now
    if now >= lastHeard + environment.timings.silenceLimit { return close(.normal, reason: "silent") }
    if now >= max(lastHeard, lastAsk ?? lastHeard) + environment.timings.pingAfter {
      lastAsk = now
      // None is asked while the connection takes no writes; the next is due as if it had been.
      if context.channel.isWritable {
        lastPingID += 1
        send(.ping(requestID: lastPingID, .ask))
      }
    }
    lookForSilence()
  }

  // MARK: Writing

  func channelWritabilityChanged(context: ChannelHandlerContext) {
    if context.channel.isWritable {
      if let ping = unansweredPing { answerPing(ping) }
      if let id = unansweredAsk { answerAsk(id) }
    }
    context.fireChannelWritabilityChanged()
  }

  /// Answers a WebSocket ping with a pong of its payload, or holds it as the latest unanswered while the connection
  /// takes no writes, in place of one held before.
  private func answerPing(_ payload: ByteBuffer) {
    guard context?.channel.isWritable == true else {
      if unansweredPing != nil { coalesced() }
      unansweredPing = payload
      return
    }
    unansweredPing = nil
    write(.pong, payload, promise: nil)
  }

  /// Echoes the `ping` asked as `id`, or holds it as the latest unanswered while the connection takes no writes, in
  /// place of one held before.
  private func answerAsk(_ id: UInt64) {
    guard context?.channel.isWritable == true else {
      if unansweredAsk != nil { coalesced() }
      unansweredAsk = id
      return
    }
    unansweredAsk = nil
    send(.ping(requestID: id, .echo))
  }

  private func coalesced() { environment.metrics.increment(MetricCatalog.modelLinkEchoesCoalescedTotal) }

  /// Writes a reply, an `ended` or an answer given at once, for the exchanges; `written` is told whether it was
  /// written whole.
  fileprivate func reply(_ message: LinkMessage, written: @escaping @Sendable (Bool) -> Void) {
    guard let context, !isClosing else { return written(false) }
    guard let bytes = try? environment.interleaving.replying(message).encoded() else { return written(false) }
    let promise = context.eventLoop.makePromise(of: Void.self)
    promise.futureResult.whenComplete { result in
      switch result {
      case .success: written(true)
      case .failure: written(false)
      }
    }
    write(.binary, context.channel.allocator.buffer(bytes: bytes), promise: promise)
  }

  /// Writes `message` of the link's own: the sign-in or a ping.
  private func send(_ message: LinkMessage) {
    guard let context, !isClosing, let bytes = try? message.encoded() else { return }
    write(.binary, context.channel.allocator.buffer(bytes: bytes), promise: nil)
  }

  /// Writes one frame, masked, as a client masks every frame it sends.
  private func write(_ opcode: WebSocketOpcode, _ data: ByteBuffer, promise: EventLoopPromise<Void>?) {
    guard let context else {
      promise?.fail(ChannelError.ioOnClosedChannel)
      return
    }
    let frame = WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: data)
    context.writeAndFlush(wrapOutboundOut(frame), promise: promise)
  }

  // MARK: Closing

  /// Closes the link with `code`, for `reason`, then the connection once the close is written.
  fileprivate func close(_ code: LinkCloseCode, reason: String) {
    guard let context, !isClosing else { return }
    end.close = .dialer(code, reason: reason)
    finish()
    var data = context.channel.allocator.buffer(capacity: 2)
    data.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(code.rawValue)))
    closeAfterWriting(data, context)
  }

  /// The coordinator closed the link: its close is answered with the same code, as WebSocket asks, or `1002` when it
  /// carried a code no endpoint may send or was too short to hold one.
  private func peerClosed(_ frame: WebSocketFrame) {
    guard let context else { return }
    var data = frame.data
    let carried = data.readableBytes > 0
    let code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    let text = data.readString(length: data.readableBytes)
    let answered =
      carried
      ? code.flatMap { LinkCloseCode.mayBeSent($0) ? $0 : nil } ?? LinkCloseCode.protocolError.rawValue : nil
    end.close = .listener(
      code: code, answered: answered, replaced: code == LinkCloseCode.normal.rawValue && text == "replaced")
    finish()
    var echo = context.channel.allocator.buffer(capacity: 2)
    if let answered { echo.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(answered))) }
    closeAfterWriting(echo, context)
  }

  private func closeAfterWriting(_ data: ByteBuffer, _ context: ChannelHandlerContext) {
    let channel = context.channel
    let closing = environment.interleaving.closingConnection
    let written = context.eventLoop.makePromise(of: Void.self)
    written.futureResult.whenComplete { _ in closing { channel.close(promise: nil) } }
    closeWait = context.eventLoop.assumeIsolated().scheduleTask(in: environment.timings.closeWait) {
      closing { channel.close(promise: nil) }
    }
    write(.connectionClose, data, promise: written)
  }

  /// Ends the link, once: no timer runs on, every session it owed an answer ends, and the dialer is told how it ended.
  private func finish() {
    guard !isClosing else { return }
    let link = link
    phase = .closing
    for timer in [answerWait, silence] { timer?.cancel() }
    answerWait = nil
    silence = nil
    message = nil
    unansweredPing = nil
    unansweredAsk = nil
    if let link { end.sessionsEnded = link.end() }
    ended.succeed(end)
  }
}
