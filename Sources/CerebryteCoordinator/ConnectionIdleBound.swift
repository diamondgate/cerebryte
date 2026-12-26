import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import CerebryteScrape
import Logging
import NIOCore
import NIOHTTPTypes
import Synchronization

/// The control API listener's bound on a connection's idle time, one handler to each connection, in place of the
/// server's own idle timeout, so each connection it closes is counted (docs/operations.md, "Connection limits").
///
/// - A connection is idle while it reads no part of a request and writes the end of no answer, and no request on it
///   waits for its answer: from when it opens, and between requests. A request waiting for its answer, as a claim
///   does, is never idle, however long it waits.
/// - An answer counts as written once its bytes are all sent. While bytes of answers wait to be sent, from
///   ``AnswerWait/began`` to ``AnswerWait/ended``, the bound stands down and the write bounds hold the connection
///   instead (``WriteStallBound``); it runs again from the end of the wait, the look that finds them all sent. So a
///   client reading a large answer slowly is held to the write bounds' rate and cap, not cut off at this bound.
/// - Past `connection_idle_seconds` idle, the connection is closed, counted in `listener_idle_closed_total` and
///   logged as `listener_idle` at most once per window.
/// - Once the read deadline's handler starts closing the connection (``RequestReadDeadline/Lingering``), the bound
///   stands down: that handler ends the connection, and counts it, so this one neither closes nor counts it.
///
/// It sits after the read deadline's handler, where the server's own idle handler sat, so it sees what that one saw:
/// not a 408 the read deadline writes, nor what arrives once that handler throws it away.
final class ConnectionIdleBound: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  /// Seconds between two `listener_idle` lines of one listener; the closings between are counted.
  static let logWindowSeconds: Int64 = 60

  private let closings: Closings
  private var active = false
  /// Requests whose head has arrived and whose answer has not ended.
  private var requestsInProgress = 0
  /// Whether a request's head has arrived and its end has not.
  private var reading = false
  /// When a part of a request was last read, or the last answer ended.
  private var lastActive = NIODeadline.uptimeNanoseconds(0)
  private var look: Scheduled<Void>?
  /// Whether the read deadline's handler is closing the connection.
  private var standingDown = false
  /// Whether bytes of answers wait to be sent.
  private var answersWaiting = false

  init(closings: Closings) { self.closings = closings }

  func handlerAdded(context: ChannelHandlerContext) {
    if context.channel.isActive { becameActive(context) }
  }

  func handlerRemoved(context: ChannelHandlerContext) { stopLooking() }

  func channelActive(context: ChannelHandlerContext) {
    becameActive(context)
    context.fireChannelActive()
  }

  func channelInactive(context: ChannelHandlerContext) {
    active = false
    stopLooking()
    context.fireChannelInactive()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    lastActive = context.eventLoop.now
    switch unwrapInboundIn(data) {
    case .head:
      reading = true
      requestsInProgress += 1
    case .body:
      break
    case .end:
      reading = false
    }
    context.fireChannelRead(data)
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    switch event {
    case is RequestReadDeadline.Lingering:
      standingDown = true
      stopLooking()
    case AnswerWait.began as AnswerWait:
      answersWaiting = true
      stopLooking()
    case AnswerWait.ended as AnswerWait:
      answersWaiting = false
      // The last answer is written now that it is all sent; a request still to arrive keeps its own parts' time.
      if requestsInProgress == 0 { lastActive = context.eventLoop.now }
      if active { lookAt(context, at: lastActive + .seconds(closings.seconds)) }
    default:
      context.fireUserInboundEventTriggered(event)
    }
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    if case .end = unwrapOutboundIn(data) {
      requestsInProgress -= 1
      if requestsInProgress == 0, active {
        lastActive = context.eventLoop.now
        lookAt(context, at: lastActive + .seconds(closings.seconds))
      }
    }
    context.write(data, promise: promise)
  }

  private func becameActive(_ context: ChannelHandlerContext) {
    guard !active else { return }
    active = true
    lastActive = context.eventLoop.now
    lookAt(context, at: lastActive + .seconds(closings.seconds))
  }

  /// Looks at the connection at `deadline`, unless a look is already due.
  private func lookAt(_ context: ChannelHandlerContext, at deadline: NIODeadline) {
    guard look == nil, !standingDown, !answersWaiting else { return }
    look = context.eventLoop.assumeIsolated().scheduleTask(deadline: deadline) {
      self.look = nil
      self.lookedAt(context)
    }
  }

  private func lookedAt(_ context: ChannelHandlerContext) {
    // A request waiting for its answer is not idle: the bound runs again once its answer ends.
    guard active, reading || requestsInProgress == 0 else { return }
    let idleUntil = lastActive + .seconds(closings.seconds)
    guard context.eventLoop.now >= idleUntil else {
      lookAt(context, at: idleUntil)
      return
    }
    closings.record()
    context.close(promise: nil)
  }

  private func stopLooking() {
    look?.cancel()
    look = nil
  }

  /// One listener's connections closed idle: each counted, and logged at most once per window.
  final class Closings: Sendable {
    let listener: ListenerLabel
    let seconds: Int64
    private let metrics: MetricRegistry
    private let clock: any WallClock
    private let logger: Logger
    private let window = Mutex(EventWindow(seconds: ConnectionIdleBound.logWindowSeconds))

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
      metrics.increment(MetricCatalog.listenerIdleClosedTotal, labels: [LabelValue(listener)])
      let now = wholeSeconds(clock.now())
      guard let suppressed = window.withLock({ $0.admit(listener.rawValue, at: now) }) else { return }
      logger.info(
        "listener_idle",
        metadata: [
          "listener": "\(listener.rawValue)", "connection_idle_seconds": "\(seconds)",
          "suppressed": "\(suppressed)",
        ])
    }
  }
}
