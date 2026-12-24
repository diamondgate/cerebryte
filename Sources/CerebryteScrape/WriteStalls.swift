import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import HummingbirdCore
import Logging
import NIOCore
import Synchronization

/// A listener's connections, set up and served as `base` sets them up and serves them, each with its bound on how long
/// the bytes of its answers may wait to be sent (``WriteStallBound``).
struct ClosingStalledConnections<Base: ServerChildChannel>: ServerChildChannel {
  let base: Base
  let stalls: WriteStalls

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Base.Value> {
    // Added before `base` adds its handlers after it, so it stays next to the socket and sees every byte written.
    channel.eventLoop.makeCompletedFuture {
      try channel.pipeline.syncOperations.addHandler(WriteStallBound(stalls: stalls))
    }
    .flatMap { base.setup(channel: channel, logger: logger) }
  }

  func handle(value: Base.Value, logger: Logger) async { await base.handle(value: value, logger: logger) }
}

/// A connection's bound on how long the bytes of its answers may wait with none of them sent (docs/operations.md,
/// "Connection limits"). Neither the read deadline nor the idle bound applies while a request waits for its answer,
/// so without it a client that sends requests back to back and reads none of the answers would hold its connection
/// for as long as it liked.
///
/// - Once bytes are left waiting after a flush, they are looked at every ``lookInterval``: each look that finds more
///   of them sent than the last is progress. Past ``WriteStalls/seconds`` with bytes waiting and no progress, the
///   connection is closed, its bytes still waiting thrown away, counted in `listener_write_stall_closed_total` and
///   logged as `listener_write_stall` at most once per window. So it closes up to one look past the bound.
/// - It sees progress only when the client's TCP stack takes bytes and the socket has room again, which happens in
///   steps the client's buffering sets, up to about 1 MB as measured on macOS, where the listeners run. A reader
///   slower than about one step per bound can be closed however steadily it reads; for a single answer the idle bound
///   is stricter, so this one mainly limits pipelined connections. On Linux, where only this library builds, the step
///   is set by the server's own send buffer, which can grow to the kernel's `tcp_wmem` maximum.
/// - Nothing is looked at while nothing waits, so a connection whose answers go out at once costs no timer.
///
/// It sits first in the pipeline, next to the socket, so it counts the bytes written as the socket takes them, and
/// reads how many the channel holds unsent.
final class WriteStallBound: ChannelOutboundHandler, RemovableChannelHandler {
  typealias OutboundIn = IOData
  typealias OutboundOut = IOData

  /// How often bytes waiting are looked at.
  static let lookInterval = TimeAmount.seconds(1)

  private let stalls: WriteStalls
  /// Bytes written to the channel since the connection opened, sent or not.
  private var written = 0
  /// Bytes sent as of the last look, and when that look found them more than the one before it did.
  private var sent = 0
  private var lastProgress = NIODeadline.uptimeNanoseconds(0)
  private var look: Scheduled<Void>?

  init(stalls: WriteStalls) { self.stalls = stalls }

  func handlerRemoved(context: ChannelHandlerContext) {
    look?.cancel()
    look = nil
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    written += unwrapOutboundIn(data).readableBytes
    context.write(data, promise: promise)
  }

  func flush(context: ChannelHandlerContext) {
    context.flush()
    // Bytes left once the socket has taken what it would start the wait; one already running goes on.
    guard look == nil, let waiting = waiting(context), waiting > 0 else { return }
    sent = written - waiting
    lastProgress = context.eventLoop.now
    lookAgain(context)
  }

  private func lookAgain(_ context: ChannelHandlerContext) {
    look = context.eventLoop.assumeIsolated().scheduleTask(in: Self.lookInterval) {
      self.look = nil
      self.lookAtWaiting(context)
    }
  }

  private func lookAtWaiting(_ context: ChannelHandlerContext) {
    guard let waiting = waiting(context), waiting > 0 else { return }
    let now = context.eventLoop.now
    if written - waiting > sent {
      sent = written - waiting
      lastProgress = now
    } else if now - lastProgress >= .seconds(stalls.seconds) {
      stalls.record()
      context.close(promise: nil)
      return
    }
    lookAgain(context)
  }

  /// The bytes the channel holds unsent; nil once it is closed.
  private func waiting(_ context: ChannelHandlerContext) -> Int? {
    try? context.channel.syncOptions?.getOption(.bufferedWritableBytes)
  }
}

/// One listener's connections closed with their answers stalled: each counted, and logged at most once per window.
public final class WriteStalls: Sendable {
  /// Seconds between two `listener_write_stall` lines of one listener; the closings between are counted.
  static let logWindowSeconds: Int64 = 60

  let listener: ListenerLabel
  /// The bound: seconds bytes of a connection's answers may wait with none of them sent.
  let seconds: Int64
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let window = Mutex(EventWindow(seconds: WriteStalls.logWindowSeconds))

  /// - Parameters:
  ///   - clock: wall time for the log's window.
  public init(
    listener: ListenerLabel, seconds: Int64, metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) {
    self.listener = listener
    self.seconds = seconds
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
  }

  func record() {
    metrics.increment(MetricCatalog.listenerWriteStallClosedTotal, labels: [LabelValue(listener)])
    let now = wholeSeconds(clock.now())
    guard let suppressed = window.withLock({ $0.admit(listener.rawValue, at: now) }) else { return }
    logger.warning(
      "listener_write_stall",
      metadata: [
        "listener": "\(listener.rawValue)", "write_stall_seconds": "\(seconds)",
        "suppressed": "\(suppressed)",
      ])
  }
}
