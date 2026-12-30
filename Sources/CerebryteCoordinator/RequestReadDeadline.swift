import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import HTTPTypes
import Logging
import NIOCore
import NIOHTTPTypes
import Synchronization

/// The control API listener's deadline for reading a request whole, one handler to each connection
/// (docs/operations.md, "Connection limits"). The server's idle timeout restarts on every part of a request it reads,
/// so without it a request sent a byte at a time would hold its connection for as long as its client liked.
///
/// - From a request's first byte, its head and body have `request_read_seconds` to arrive whole; past them it is
///   answered `408 Request Timeout` and the connection closed, counted in `listener_read_deadline_closed_total` and
///   logged as `listener_read_deadline` at most once per window. Between requests only the idle bound applies, and
///   while a request that has all arrived waits for its answer, as a claim does, neither does.
/// - A request answered before it has all arrived, such as one refused before its body is read, has its connection
///   closed once the answer is written, rather than read on. The answer carries `Connection: close`.
/// - Either close shuts the connection's write side first and throws away what the client still sends, until it
///   closes its own side or the request's deadline passes: for a 408, one more deadline; for an answer sent before
///   the request arrived whole, the deadline it already had. Closed with bytes of the request unread, the socket
///   would be reset, and the reset can reach the client before it reads the answer. As it starts, ``Lingering`` is
///   raised to the handlers after it, so the idle bound stands down: the connection's end is this handler's.
///
/// It sits after the HTTP decoder, so it sees a request's parts as they are read from the socket, before the
/// handler takes them. On the API listener it is added once the connection's first request has been handed over
/// (``GatewayLinkChannel``), and the deadline of that request runs from its first byte, which ``UpgradeWindow`` saw.
final class RequestReadDeadline: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  /// Seconds between two `listener_read_deadline` lines of one listener; the closings between are counted.
  static let logWindowSeconds: Int64 = 60

  /// Raised to the handlers after this one when the connection starts closing: from then on, it is this handler that
  /// closes it.
  struct Lingering {}

  private let closings: Closings
  /// When the first bytes of the request being read arrived, before this handler was added; nil once its deadline is
  /// set.
  private var readingSince: NIODeadline?
  /// The deadline of the request being read, from its first byte; none between requests.
  private var deadline: Scheduled<Void>?
  /// Whether a request's head has arrived and its end has not.
  private var reading = false
  /// Whether the current read of the socket gave any part of a request.
  private var partsInThisRead = false
  /// Requests that have all arrived, and answers begun, on this connection. Answers go in the order of their requests,
  /// so an answer begun while fewer requests have arrived than answers have begun is to one still arriving.
  private var requestsArrived = 0
  private var answersBegun = 0
  private var answersEnded = 0
  private var closeOnceAnswered = false
  /// Whether the connection is closing: its write side shut, or about to be once the last answer is written, and
  /// what arrives thrown away.
  private var lingering = false

  /// - Parameter readingSince: when the first bytes of the connection's first request arrived, when they did before
  ///   the handler was added; its deadline runs from then.
  init(closings: Closings, readingSince: NIODeadline? = nil) {
    self.closings = closings
    self.readingSince = readingSince
  }

  func handlerRemoved(context: ChannelHandlerContext) { disarm() }

  func channelInactive(context: ChannelHandlerContext) {
    disarm()
    context.fireChannelInactive()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !lingering else { return }
    switch unwrapInboundIn(data) {
    case .head:
      reading = true
      if deadline == nil { arm(context) }
    case .body:
      break
    case .end:
      reading = false
      requestsArrived += 1
      disarm()
    }
    partsInThisRead = true
    context.fireChannelRead(data)
  }

  func channelReadComplete(context: ChannelHandlerContext) {
    guard !lingering else { return }
    // Bytes that made no part, between requests: the start of a head that has not all arrived. Bytes of the next
    // request that came in the read that ended the last start its deadline at its next read, or at its head.
    if !partsInThisRead, !reading, deadline == nil { arm(context) }
    partsInThisRead = false
    context.fireChannelReadComplete()
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    guard lingering, case ChannelEvent.inputClosed = event else {
      context.fireUserInboundEventTriggered(event)
      return
    }
    context.close(promise: nil)
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    guard !lingering else {
      promise?.fail(ChannelError.outputClosed)
      return
    }
    switch unwrapOutboundIn(data) {
    case .head(var response) where response.status.kind != .informational:
      answersBegun += 1
      guard requestsArrived < answersBegun else { break }
      closeOnceAnswered = true
      response.headerFields[.connection] = "close"
      context.write(wrapOutboundOut(.head(response)), promise: promise)
      return
    case .end where closeOnceAnswered:
      linger(context, after: data, promise: promise)
      return
    case .end:
      answersEnded += 1
    default:
      break
    }
    context.write(data, promise: promise)
  }

  private func arm(_ context: ChannelHandlerContext) {
    let since = readingSince ?? context.eventLoop.now
    readingSince = nil
    deadline = context.eventLoop.assumeIsolated().scheduleTask(deadline: since + .seconds(closings.seconds)) {
      self.deadline = nil
      self.deadlinePassed(context)
    }
  }

  private func deadlinePassed(_ context: ChannelHandlerContext) {
    guard !lingering else {
      context.close(promise: nil)
      return
    }
    closings.record()
    // A 408 while an answer is still owed, or still being written, would be read as that answer, or inside it.
    guard answersBegun == requestsArrived, answersEnded == requestsArrived else {
      context.close(promise: nil)
      return
    }
    let timedOut = HTTPResponse(
      status: .requestTimeout, headerFields: [.connection: "close", .contentLength: "0"])
    context.write(wrapOutboundOut(.head(timedOut)), promise: nil)
    linger(context, after: wrapOutboundOut(.end(nil)), promise: nil)
  }

  /// Writes `last`, the end of the connection's last answer, then shuts its write side, throwing away what arrives
  /// until the client closes its side or the deadline passes.
  private func linger(_ context: ChannelHandlerContext, after last: NIOAny, promise: EventLoopPromise<Void>?)
  {
    lingering = true
    context.fireUserInboundEventTriggered(Lingering())
    let written = context.eventLoop.makePromise(of: Void.self)
    if let promise { written.futureResult.cascade(to: promise) }
    written.futureResult.assumeIsolated().whenComplete { _ in context.close(mode: .output, promise: nil) }
    context.writeAndFlush(last, promise: written)
    if deadline == nil { arm(context) }
  }

  private func disarm() {
    deadline?.cancel()
    deadline = nil
  }

  /// One listener's connections closed at the deadline: each counted, and logged at most once per window.
  final class Closings: Sendable {
    let listener: ListenerLabel
    let seconds: Int64
    private let metrics: MetricRegistry
    private let clock: any WallClock
    private let logger: Logger
    private let window = Mutex(EventWindow(seconds: RequestReadDeadline.logWindowSeconds))

    /// - Parameters:
    ///   - clock: wall time for the log's window.
    init(
      listener: ListenerLabel, seconds: Int64, metrics: MetricRegistry, clock: any WallClock, logger: Logger
    ) {
      self.listener = listener
      self.seconds = seconds
      self.metrics = metrics
      self.clock = clock
      self.logger = logger
    }

    func record() {
      metrics.increment(MetricCatalog.listenerReadDeadlineClosedTotal, labels: [LabelValue(listener)])
      let now = wholeSeconds(clock.now())
      guard let suppressed = window.withLock({ $0.admit(listener.rawValue, at: now) }) else { return }
      logger.warning(
        "listener_read_deadline",
        metadata: [
          "listener": "\(listener.rawValue)", "request_read_seconds": "\(seconds)",
          "suppressed": "\(suppressed)",
        ])
    }
  }
}
