import NIOCore
import NIOHTTP1

/// The control API listener's bounds on a connection until its first request is handed over to be served or the
/// connection is upgraded to a gateway link (docs/operations.md, "Connection limits"). Until then the request read
/// deadline and the idle bound are not in place: NIO's upgrade handler holds the first request back until it can tell
/// whether it asks for the link, and only then are the handlers of an HTTP connection added (``GatewayLinkChannel``).
///
/// - From when the connection opens until its first bytes arrive, the idle bound: past `connection_idle_seconds` with
///   none, the connection is closed, counted and logged as ``ConnectionIdleBound`` closes one.
/// - From its first bytes, its first request's head has `request_read_seconds` to arrive whole: past them it is
///   answered `408 Request Timeout`, counted and logged as ``RequestReadDeadline`` answers one. The deadline of the
///   request handed over runs on from those bytes, so a request trickled in has no more time for coming first.
/// - A head that does not parse is answered `400 Bad Request`, as the server answers one.
/// - Either answer says it closes the connection, then shuts its write side and throws away what arrives, until the
///   client closes its side or one more deadline passes, when it closes the connection.
/// - As the server stops, a connection whose first request has not been handed over is closed: nothing of it is being
///   answered yet.
/// - A first request that asks for an upgrade `upgrades` refuses has its `Upgrade` header dropped, so it is served as
///   any other: NIO's upgrade handler sends a request it finds no upgrader for nowhere, and so answers it never. An
///   HTTP server may ignore `Upgrade`, and the API reads it nowhere.
///
/// It sits after the HTTP decoder and before the upgrade handler, so it sees what the decoder makes of the bytes, and
/// leaves the pipeline once the first request is handed over or upgraded (``handOver()``).
final class UpgradeWindow: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPServerRequestPart
  typealias InboundOut = HTTPServerRequestPart
  typealias OutboundOut = HTTPServerResponsePart

  private let readDeadline: RequestReadDeadline.Closings
  private let idle: ConnectionIdleBound.Closings
  private let upgrades: (HTTPRequestHead) -> Bool
  private var context: ChannelHandlerContext?
  /// The idle bound before the first bytes, the read deadline after them, or the end of the wait once answered.
  private var look: Scheduled<Void>?
  /// When the first bytes arrived.
  private var firstBytes: NIODeadline?
  /// Whether the current read of the socket gave any part of a request.
  private var partsInThisRead = false
  /// Whether the first request's head has passed.
  private var sawHead = false
  /// Whether the connection was answered and is closing: what arrives is thrown away.
  private var lingering = false

  /// - Parameter upgrades: whether the upgrade handler upgrades the connection for a first request of this head.
  init(
    readDeadline: RequestReadDeadline.Closings, idle: ConnectionIdleBound.Closings,
    upgrades: @escaping (HTTPRequestHead) -> Bool
  ) {
    self.readDeadline = readDeadline
    self.idle = idle
    self.upgrades = upgrades
  }

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
    if context.channel.isActive { opened(context) }
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    stopLooking()
    self.context = nil
  }

  func channelActive(context: ChannelHandlerContext) {
    opened(context)
    context.fireChannelActive()
  }

  func channelInactive(context: ChannelHandlerContext) {
    stopLooking()
    context.fireChannelInactive()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !lingering else { return }
    if firstBytes == nil { started(context) }
    partsInThisRead = true
    guard !sawHead, case .head(var head) = unwrapInboundIn(data) else { return context.fireChannelRead(data) }
    sawHead = true
    if !upgrades(head) { head.headers.remove(name: "upgrade") }
    context.fireChannelRead(wrapInboundOut(.head(head)))
  }

  func channelReadComplete(context: ChannelHandlerContext) {
    guard !lingering else { return }
    // Bytes that made no part: the start of a head that has not all arrived.
    if firstBytes == nil, !partsInThisRead { started(context) }
    partsInThisRead = false
    context.fireChannelReadComplete()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    guard error is HTTPParserError, !lingering else {
      context.fireErrorCaught(error)
      return
    }
    answer(.badRequest, context)
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    switch event {
    case ChannelEvent.inputClosed where lingering, is ChannelShouldQuiesceEvent:
      context.close(promise: nil)
    default:
      context.fireUserInboundEventTriggered(event)
    }
  }

  /// Leaves the pipeline as the connection's first request is handed over or upgraded, answering when its first bytes
  /// arrived, for its read deadline.
  func handOver() -> NIODeadline? {
    stopLooking()
    if let context { context.pipeline.syncOperations.removeHandler(context: context, promise: nil) }
    return firstBytes
  }

  private func opened(_ context: ChannelHandlerContext) {
    guard look == nil, firstBytes == nil, !lingering else { return }
    lookAt(context, in: idle.seconds) {
      self.idle.record()
      context.close(promise: nil)
    }
  }

  private func started(_ context: ChannelHandlerContext) {
    stopLooking()
    firstBytes = context.eventLoop.now
    lookAt(context, in: readDeadline.seconds) {
      self.readDeadline.record()
      self.answer(.requestTimeout, context)
    }
  }

  /// Answers `status`, saying the connection closes, then shuts its write side, throwing away what arrives until the
  /// client closes its side or the deadline passes: the one it already had, or one more after a 408.
  private func answer(_ status: HTTPResponseStatus, _ context: ChannelHandlerContext) {
    lingering = true
    let head = HTTPResponseHead(
      version: .http1_1, status: status,
      headers: HTTPHeaders([("connection", "close"), ("content-length", "0")]))
    context.write(wrapOutboundOut(.head(head)), promise: nil)
    let written = context.eventLoop.makePromise(of: Void.self)
    written.futureResult.assumeIsolated().whenComplete { _ in context.close(mode: .output, promise: nil) }
    context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: written)
    if look == nil { lookAt(context, in: readDeadline.seconds) { context.close(promise: nil) } }
  }

  private func lookAt(_ context: ChannelHandlerContext, in seconds: Int64, _ passed: @escaping () -> Void) {
    look = context.eventLoop.assumeIsolated().scheduleTask(in: .seconds(seconds)) {
      self.look = nil
      passed()
    }
  }

  private func stopLooking() {
    look?.cancel()
    look = nil
  }
}
