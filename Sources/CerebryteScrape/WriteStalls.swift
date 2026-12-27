import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import HummingbirdCore
import Logging
import NIOCore
import Synchronization

/// A listener's connections, set up and served as `base` sets them up and serves them, each with its bounds on how
/// the bytes of its answers are delivered (``WriteStallBound``).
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

/// Raised to a connection's handlers after its write bounds as bytes of its answers begin to wait to be sent, and
/// as that wait ends, or the bounds are removed during it (``WriteStallBound``). The control API listener's idle bound
/// stands down between the two.
public enum AnswerWait: Sendable {
  case began, ended
}

/// A connection's bounds on delivering the bytes of its answers (docs/operations.md, "Connection limits"): an average
/// rate after an allowance, and a cap on how long they may wait. Neither the read deadline nor the idle bound applies
/// while bytes of answers wait, so without them a client that sends requests back to back and reads the answers
/// slowly, or not at all, would hold its connection for as long as it liked.
///
/// - A wait begins at a flush after which the channel holds bytes unsent, when no wait is under way, and ends at the
///   first look that finds none unsent. Its count starts before that flush, so the bytes the flush hands the kernel
///   are sent within it: a kernel may take most of an answer at once, then take no more for longer than the
///   allowance while its client reads them. Bytes all sent and more written between two looks do not end it: the wait
///   goes on, and counts the bytes sent meanwhile. A wait that ends is forgotten: the next begins with a count of its
///   own, from its own start, with the whole allowance. ``AnswerWait`` is raised as each begins and ends, and ends
///   one under way as the handler is removed.
/// - A wait is looked at every ``lookInterval`` from its start. A look that finds fewer bytes sent since the wait
///   began than ``WriteStalls/minimumBytesPerSecond`` × (seconds waited − ``WriteStalls/allowanceSeconds``) closes
///   the connection, counted in `listener_write_stall_closed_total` and logged as `listener_write_stall`. A wait still
///   under way ``WriteStalls/maximumWaitSeconds`` from its start closes it, looked at exactly then, counted in
///   `listener_write_wait_closed_total` and logged as `listener_write_wait`; a look past both counts the rate. Either
///   throws away the bytes still waiting, and is logged at most once per window. `listener_connections_waiting`
///   counts the connections whose wait is under way.
/// - A byte counts as sent once the kernel takes it, which is never after the client reads it. So a client that asks
///   for one answer at a time and reads it at the rate or above is never closed by it, whatever steps its kernel's
///   buffering or the listener's take bytes in: the measure runs from the start of the wait, not over a window that
///   can fall between two steps. A wait that begins while bytes sent earlier are still buffered, unread, as a
///   pipelining client's may, holds its client to reading that backlog within the allowance at the rate.
/// - Nothing is looked at while nothing waits, so a connection whose answers go out at once costs no timer.
///
/// It sits first in the pipeline, next to the socket, so it counts the bytes written as the socket takes them, and
/// reads how many the channel holds unsent.
final class WriteStallBound: ChannelOutboundHandler, RemovableChannelHandler {
  typealias OutboundIn = IOData
  typealias OutboundOut = IOData

  /// How often a wait is looked at. A test may look at another interval, to pin the rules apart from it.
  static let lookInterval = TimeAmount.seconds(1)

  /// A wait under way: when it began, the bytes sent before it did, and when it is next looked at.
  private struct Wait {
    let began: NIODeadline
    let sentBefore: Int
    var nextLook: NIODeadline
  }

  private let stalls: WriteStalls
  private let lookInterval: TimeAmount
  /// Bytes written to the channel since the connection opened, sent or not.
  private var written = 0
  private var wait: Wait?
  private var look: Scheduled<Void>?

  init(stalls: WriteStalls, lookInterval: TimeAmount = WriteStallBound.lookInterval) {
    self.stalls = stalls
    self.lookInterval = lookInterval
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    look?.cancel()
    look = nil
    guard wait != nil else { return }
    wait = nil
    stalls.waitEnded()
    // So no handler after it that stands down while answers wait, as the idle bound does, is left down.
    context.fireUserInboundEventTriggered(AnswerWait.ended)
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    written += unwrapOutboundIn(data).readableBytes
    context.write(data, promise: promise)
  }

  func flush(context: ChannelHandlerContext) {
    // Counted before the socket takes any, so the bytes this flush sends count within a wait it begins.
    let unsentBefore = wait == nil ? unsent(context) : nil
    context.flush()
    // Bytes left once the socket has taken what it would start a wait; one already under way goes on.
    guard wait == nil, let unsentBefore, let unsent = unsent(context), unsent > 0 else { return }
    let now = context.eventLoop.now
    wait = Wait(began: now, sentBefore: written - unsentBefore, nextLook: now + lookInterval)
    stalls.waitBegan()
    lookAgain(context)
    context.fireUserInboundEventTriggered(AnswerWait.began)
  }

  /// Looks at the wait at its next look, or at its cap if that comes first.
  private func lookAgain(_ context: ChannelHandlerContext) {
    guard let wait else { return }
    let deadline = min(wait.nextLook, wait.began + .seconds(stalls.maximumWaitSeconds))
    look = context.eventLoop.assumeIsolated().scheduleTask(deadline: deadline) {
      self.look = nil
      self.lookedAt(context)
    }
  }

  private func lookedAt(_ context: ChannelHandlerContext) {
    guard let wait, let unsent = unsent(context) else { return }
    guard unsent > 0 else {
      self.wait = nil
      stalls.waitEnded()
      context.fireUserInboundEventTriggered(AnswerWait.ended)
      return
    }
    let now = context.eventLoop.now
    let waited = now - wait.began
    if fallsShort(sent: written - unsent - wait.sentBefore, in: waited) {
      stalls.recordTooSlow()
      context.close(promise: nil)
      return
    }
    guard waited < .seconds(stalls.maximumWaitSeconds) else {
      stalls.recordTooLong()
      context.close(promise: nil)
      return
    }
    if now >= wait.nextLook { self.wait?.nextLook = wait.nextLook + lookInterval }
    lookAgain(context)
  }

  /// Whether `sent` bytes in `waited` are fewer than the rate asks of the time past the allowance. Exact: the bytes
  /// and the nanoseconds are compared whole, never rounded.
  private func fallsShort(sent: Int, in waited: TimeAmount) -> Bool {
    let held = waited - .seconds(stalls.allowanceSeconds)
    guard held > .zero else { return false }
    return Int128(sent) * 1_000_000_000 < Int128(stalls.minimumBytesPerSecond) * Int128(held.nanoseconds)
  }

  /// The bytes the channel holds unsent; nil once it is closed.
  private func unsent(_ context: ChannelHandlerContext) -> Int? {
    try? context.channel.syncOptions?.getOption(.bufferedWritableBytes)
  }
}

/// One listener's bounds on delivering its answers, its connections whose answers wait, and the connections it closed
/// for either bound: each counted, and logged at most once per window for each bound.
public final class WriteStalls: Sendable {
  /// Seconds between two `listener_write_stall` lines of one listener, or two `listener_write_wait` lines; the
  /// closings between are counted.
  static let logWindowSeconds: Int64 = 60

  let listener: ListenerLabel
  /// The allowance: seconds of a wait the rate does not hold to, `write_stall_seconds`.
  let allowanceSeconds: Int64
  /// The rate a wait's bytes must keep to past the allowance, on average from its start.
  let minimumBytesPerSecond: Int64
  /// The cap: seconds a wait may last.
  let maximumWaitSeconds: Int64
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let tooSlowWindow = Mutex(EventWindow(seconds: WriteStalls.logWindowSeconds))
  private let tooLongWindow = Mutex(EventWindow(seconds: WriteStalls.logWindowSeconds))
  private let waiting = Mutex(0)

  /// - Parameters:
  ///   - clock: wall time for the logs' windows.
  public init(
    listener: ListenerLabel, allowanceSeconds: Int64, minimumBytesPerSecond: Int64, maximumWaitSeconds: Int64,
    metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) {
    self.listener = listener
    self.allowanceSeconds = allowanceSeconds
    self.minimumBytesPerSecond = minimumBytesPerSecond
    self.maximumWaitSeconds = maximumWaitSeconds
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
    metrics.set(MetricCatalog.listenerConnectionsWaiting, to: 0, labels: [LabelValue(listener)])
  }

  func waitBegan() { changeWaiting(by: 1) }

  func waitEnded() { changeWaiting(by: -1) }

  private func changeWaiting(by count: Int) {
    waiting.withLock { waiting in
      waiting += count
      metrics.set(
        MetricCatalog.listenerConnectionsWaiting, to: Double(waiting), labels: [LabelValue(listener)])
    }
  }

  func recordTooSlow() {
    metrics.increment(MetricCatalog.listenerWriteStallClosedTotal, labels: [LabelValue(listener)])
    guard let suppressed = admit(in: tooSlowWindow) else { return }
    logger.warning(
      "listener_write_stall",
      metadata: [
        "listener": "\(listener.rawValue)", "write_stall_seconds": "\(allowanceSeconds)",
        "write_min_bytes_per_second": "\(minimumBytesPerSecond)", "suppressed": "\(suppressed)",
      ])
  }

  func recordTooLong() {
    metrics.increment(MetricCatalog.listenerWriteWaitClosedTotal, labels: [LabelValue(listener)])
    guard let suppressed = admit(in: tooLongWindow) else { return }
    logger.warning(
      "listener_write_wait",
      metadata: [
        "listener": "\(listener.rawValue)", "write_wait_max_seconds": "\(maximumWaitSeconds)",
        "suppressed": "\(suppressed)",
      ])
  }

  private func admit(in window: borrowing Mutex<EventWindow>) -> Int? {
    let now = wholeSeconds(clock.now())
    return window.withLock { $0.admit(listener.rawValue, at: now) }
  }
}

/// A listener's cap on how long its answers may wait that is shorter than the largest answer takes at its rate after
/// its allowance: it would close a client that reads at the rate. `serve`, and a worker with a scrape listener,
/// refuse to start with one, before they make or open anything in the state directory (docs/operations.md,
/// "Connection limits"). The rate is the one configured, not the least its range allows.
public struct WaitCapTooShort: Error, Equatable, CustomStringConvertible {
  /// The largest answer a listener's bounds are set to deliver whole: an enrollment response, at most 4 MiB.
  public static let largestAnswerBytes: Int64 = 4 << 20

  /// A setting, by its name, and its value.
  public struct Value: Equatable, Sendable {
    public let setting: String
    public let value: Int64

    public init(setting: String, value: Int64) {
      self.setting = setting
      self.value = value
    }
  }

  public let cap: Value
  public let rate: Value
  public let allowance: Value

  /// The shortest cap that holds the largest answer at the rate, after the allowance.
  public var needed: Int64 { Self.needed(rate: rate.value, allowance: allowance.value) }

  /// The allowance and the whole seconds the largest answer takes at `rate`, rounded up: a cap of at least this
  /// holds 4 MiB ÷ `rate` + `allowance`. `rate` is in its setting's range, so above 0.
  static func needed(rate: Int64, allowance: Int64) -> Int64 {
    allowance + (largestAnswerBytes + rate - 1) / rate
  }

  public var description: String {
    """
    \(cap.setting) is \(cap.value), shorter than a 4 MiB answer takes at \(rate.setting) \(rate.value) after \
    \(allowance.setting) \(allowance.value), so a client reading at the rate would be closed: it must be at least \
    \(needed). Raise it, raise \(rate.setting), or lower \(allowance.setting)
    """
  }

  /// Refuses `cap` when the largest answer at `rate`, after `allowance`, outlasts it.
  public static func check(cap: Value, rate: Value, allowance: Value) throws(WaitCapTooShort) {
    guard cap.value >= needed(rate: rate.value, allowance: allowance.value) else {
      throw WaitCapTooShort(cap: cap, rate: rate, allowance: allowance)
    }
  }
}
