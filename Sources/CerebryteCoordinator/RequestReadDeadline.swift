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
/// - From a request's first byte, its head and body have `request_read_seconds` to arrive whole; past them the
///   connection is closed, counted in `listener_read_deadline_closed_total` and logged as `listener_read_deadline` at
///   most once per window. Between requests, and while a request that has all arrived waits for its answer, as a
///   claim does, only the idle timeout applies.
/// - A request answered before it has all arrived, such as one refused before its body is read, has its connection
///   closed once the answer is written, rather than read on. The answer carries `Connection: close`.
///
/// It sits after the HTTP decoder, so it sees a request's parts as they are read from the socket, before the
/// handler takes them.
final class RequestReadDeadline: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  /// Seconds between two `listener_read_deadline` lines of one listener; the closings between are counted.
  static let logWindowSeconds: Int64 = 60

  private let closings: Closings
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
  private var closeOnceAnswered = false

  init(closings: Closings) { self.closings = closings }

  func handlerRemoved(context: ChannelHandlerContext) { disarm() }

  func channelInactive(context: ChannelHandlerContext) {
    disarm()
    context.fireChannelInactive()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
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
    // Bytes that made no part, between requests: the start of a head that has not all arrived. Bytes of the next
    // request that came in the read that ended the last start its deadline at its next read, or at its head.
    if !partsInThisRead, !reading, deadline == nil { arm(context) }
    partsInThisRead = false
    context.fireChannelReadComplete()
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    switch unwrapOutboundIn(data) {
    case .head(var response) where response.status.kind != .informational:
      answersBegun += 1
      guard requestsArrived < answersBegun else { break }
      closeOnceAnswered = true
      response.headerFields[.connection] = "close"
      context.write(wrapOutboundOut(.head(response)), promise: promise)
      return
    case .end where closeOnceAnswered:
      let written = context.eventLoop.makePromise(of: Void.self)
      if let promise { written.futureResult.cascade(to: promise) }
      written.futureResult.assumeIsolated().whenComplete { _ in context.close(promise: nil) }
      context.writeAndFlush(data, promise: written)
      return
    default:
      break
    }
    context.write(data, promise: promise)
  }

  private func arm(_ context: ChannelHandlerContext) {
    deadline = context.eventLoop.assumeIsolated().scheduleTask(in: .seconds(closings.seconds)) {
      self.deadline = nil
      self.closings.record()
      context.close(promise: nil)
    }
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
