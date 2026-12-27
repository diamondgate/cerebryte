import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import HummingbirdCore
import Logging
import NIOCore
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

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
///   first look that finds none unsent. Its count starts before that flush, so the bytes the flush hands the kernel,
///   and any the client acknowledges as it does, count within it. Bytes all sent and more written between two looks
///   do not end it: the wait goes on, and counts the bytes acknowledged meanwhile. A wait that ends is forgotten: the
///   next begins with a count of its own, from its own start, with the whole allowance. ``AnswerWait`` is raised as
///   each begins and ends, and ends one under way as the handler is removed.
/// - A wait is looked at every ``lookInterval`` from its start. A look that finds fewer bytes acknowledged since the
///   wait began than ``WriteStalls/minimumBytesPerSecond`` × (seconds waited − ``WriteStalls/allowanceSeconds``)
///   closes the connection, counted in `listener_write_stall_closed_total` and logged as `listener_write_stall`. A
///   wait still under way ``WriteStalls/maximumWaitSeconds`` from its start closes it, looked at exactly then, counted
///   in `listener_write_wait_closed_total` and logged as `listener_write_wait`; a look past both counts the rate.
///   Either throws away the bytes still waiting, and is logged at most once per window. `listener_connections_waiting`
///   counts the connections whose wait is under way.
/// - A byte counts once the client's TCP acknowledges it, as it arrives and before the client reads it. Bytes sent
///   before a wait began but not yet acknowledged count within it as they are, so a client that reads at the rate or
///   above is not closed by it, whether it asks for one answer at a time or pipelines its requests: the measure runs
///   from the start of the wait, not over a window that can fall between two of its kernel's steps. Bytes already in
///   the client's receive buffer as a wait begins were acknowledged before it, so a pipelining client must read one
///   step of its own kernel's window within the allowance at the rate.
/// - Where the kernel's count cannot be read, at a wait's start or at a look, the look counts the bytes the kernel
///   took since the wait began instead, as earlier releases did. They can be fewer than those acknowledged, by as
///   many as the send buffer drained, so such a wait can close a pipelining client the count would not. Each such
///   wait is counted in `listener_write_ack_unread_total` and logged as `listener_write_ack_unread`, at most once per
///   window. A listener whose start found the kernel does not count them counts every wait so (``WriteStalls``).
/// - Nothing is looked at while nothing waits, so a connection whose answers go out at once costs no timer.
///
/// It sits first in the pipeline, next to the socket, so it counts the bytes written as the socket takes them, and
/// reads how many the channel holds unsent.
final class WriteStallBound: ChannelOutboundHandler, RemovableChannelHandler {
  typealias OutboundIn = IOData
  typealias OutboundOut = IOData

  /// How often a wait is looked at. A test may look at another interval, to pin the rules apart from it.
  static let lookInterval = TimeAmount.seconds(1)

  /// Reads how many bytes of a connection its client has acknowledged since it opened, given the bytes its kernel
  /// took; nil when it cannot say.
  typealias Acknowledged = (_ channel: any Channel, _ took: Int) -> Int?

  /// What a connection's kernel has of its bytes at one moment: those the channel holds unsent, those the kernel
  /// took, and those the client acknowledged when that can be read.
  private struct Count {
    let unsent: Int
    let took: Int
    let acknowledged: Int?
  }

  /// A wait under way: when it began, its count from just before, when it is next looked at, and whether it has been
  /// counted as one whose acknowledged bytes could not be read.
  private struct Wait {
    let began: NIODeadline
    let before: Count
    var nextLook: NIODeadline
    var countedUnread = false
  }

  private let stalls: WriteStalls
  private let lookInterval: TimeAmount
  private let acknowledged: Acknowledged
  /// Bytes written to the channel since the connection opened, sent or not.
  private var written = 0
  private var wait: Wait?
  private var look: Scheduled<Void>?

  init(
    stalls: WriteStalls, lookInterval: TimeAmount = WriteStallBound.lookInterval,
    acknowledged: @escaping Acknowledged = WriteStallBound.kernelAcknowledged
  ) {
    self.stalls = stalls
    self.lookInterval = lookInterval
    self.acknowledged = acknowledged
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
    let before = wait == nil ? count(context) : nil
    context.flush()
    // Bytes left once the socket has taken what it would start a wait; one already under way goes on.
    guard wait == nil, let before, let unsent = unsent(context), unsent > 0 else { return }
    let now = context.eventLoop.now
    wait = Wait(began: now, before: before, nextLook: now + lookInterval)
    if before.acknowledged == nil { countUnread() }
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
    guard let wait, let count = count(context) else { return }
    guard count.unsent > 0 else {
      self.wait = nil
      stalls.waitEnded()
      context.fireUserInboundEventTriggered(AnswerWait.ended)
      return
    }
    let now = context.eventLoop.now
    let waited = now - wait.began
    if fallsShort(sent: sent(since: wait.before, to: count), in: waited) {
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

  /// The bytes acknowledged between two counts, or, when either could not read them, the bytes taken.
  private func sent(since before: Count, to now: Count) -> Int {
    if let acknowledgedBefore = before.acknowledged, let acknowledged = now.acknowledged {
      return acknowledged - acknowledgedBefore
    }
    countUnread()
    return now.took - before.took
  }

  /// Counts the wait under way, once, as one whose acknowledged bytes could not be read.
  private func countUnread() {
    guard wait?.countedUnread == false else { return }
    wait?.countedUnread = true
    stalls.recordAcknowledgmentsUnread()
  }

  /// Whether `sent` bytes in `waited` are fewer than the rate asks of the time past the allowance. Exact: the bytes
  /// and the nanoseconds are compared whole, never rounded.
  private func fallsShort(sent: Int, in waited: TimeAmount) -> Bool {
    let held = waited - .seconds(stalls.allowanceSeconds)
    guard held > .zero else { return false }
    return Int128(sent) * 1_000_000_000 < Int128(stalls.minimumBytesPerSecond) * Int128(held.nanoseconds)
  }

  /// What the kernel has of the connection's bytes now; nil once it is closed. The bytes taken and those acknowledged
  /// are read back to back, so the count of one is never skewed by bytes the other has not seen. A count with nothing
  /// unsent begins no wait and ends one, so it reads nothing of the kernel.
  private func count(_ context: ChannelHandlerContext) -> Count? {
    guard let unsent = unsent(context) else { return nil }
    let took = written - unsent
    let reads = unsent > 0 && stalls.readsAcknowledgments
    return Count(unsent: unsent, took: took, acknowledged: reads ? acknowledged(context.channel, took) : nil)
  }

  /// The bytes the channel holds unsent; nil once it is closed.
  private func unsent(_ context: ChannelHandlerContext) -> Int? {
    try? context.channel.syncOptions?.getOption(.bufferedWritableBytes)
  }

  /// The bytes acknowledged of `took` taken, when a send buffer holding `queued` of them can be: no fewer than none
  /// and no more than were taken. A buffer holding none is a real reading of every byte acknowledged.
  static func acknowledged(took: Int, queued: Int) -> Int? {
    (0...took).contains(queued) ? took - queued : nil
  }

  #if canImport(Darwin)
    /// The bytes in the socket's send buffer, sent and not yet acknowledged or not yet sent.
    private static let sendBuffer = ChannelOptions.Types.SocketOption(
      level: .socket, name: NIOBSDSocket.Option(rawValue: SO_NWRITE))

    /// The bytes the kernel took less those its send buffer still holds, `SO_NWRITE`. A channel that is not a
    /// socket's has no send buffer, and asking one for it, as a test's, would stop the process.
    static func kernelAcknowledged(_ channel: any Channel, took: Int) -> Int? {
      guard channel is SocketOptionProvider else { return nil }
      guard let queued = try? channel.syncOptions?.getOption(sendBuffer) else { return nil }
      return acknowledged(took: took, queued: Int(queued))
    }
  #elseif os(Linux)
    /// `tcpi_bytes_acked`, from `TCP_INFO`. The read completes on the connection's event loop before it returns; the
    /// listener's start checked that the kernel returns it (``WriteStalls``).
    static func kernelAcknowledged(_ channel: any Channel, took: Int) -> Int? {
      guard let provider = channel as? SocketOptionProvider else { return nil }
      var acknowledged: Int?
      let info: EventLoopFuture<TCPInfoPrefix> = provider.unsafeGetSocketOption(level: .tcp, name: .tcp_info)
      info.assumeIsolated().whenSuccess { acknowledged = Int(exactly: $0[15]) }
      return acknowledged
    }
  #else
    static func kernelAcknowledged(_ channel: any Channel, took: Int) -> Int? { nil }
  #endif
}

/// One listener's bounds on delivering its answers, its connections whose answers wait, and the connections it closed
/// for either bound: each counted, and logged at most once per window for each bound.
///
/// As it is made, before its listener accepts, it checks on Linux that the kernel's `TCP_INFO` reaches
/// `tcpi_bytes_acked` (``AcknowledgmentCheck``). The length the kernel returns depends on the kernel, not the socket,
/// so one check holds for every connection. When it does not, the listener reads no count of bytes acknowledged: it
/// logs `listener_write_ack_unavailable` once, and every wait counts the bytes the kernel took.
public final class WriteStalls: Sendable {
  /// Seconds between two `listener_write_stall` lines of one listener, two `listener_write_wait` lines, or two
  /// `listener_write_ack_unread` lines; the events between are counted.
  static let logWindowSeconds: Int64 = 60

  let listener: ListenerLabel
  /// The allowance: seconds of a wait the rate does not hold to, `write_stall_seconds`.
  let allowanceSeconds: Int64
  /// The rate a wait's bytes must keep to past the allowance, on average from its start.
  let minimumBytesPerSecond: Int64
  /// The cap: seconds a wait may last.
  let maximumWaitSeconds: Int64
  /// Whether its waits read the bytes their clients acknowledged, as its start's check found.
  let readsAcknowledgments: Bool
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let tooSlowWindow = Mutex(EventWindow(seconds: WriteStalls.logWindowSeconds))
  private let tooLongWindow = Mutex(EventWindow(seconds: WriteStalls.logWindowSeconds))
  private let unreadWindow = Mutex(EventWindow(seconds: WriteStalls.logWindowSeconds))
  private let waiting = Mutex(0)

  /// - Parameters:
  ///   - clock: wall time for the logs' windows.
  public convenience init(
    listener: ListenerLabel, allowanceSeconds: Int64, minimumBytesPerSecond: Int64, maximumWaitSeconds: Int64,
    metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) {
    self.init(
      listener: listener, allowanceSeconds: allowanceSeconds, minimumBytesPerSecond: minimumBytesPerSecond,
      maximumWaitSeconds: maximumWaitSeconds, metrics: metrics, clock: clock, logger: logger,
      tcpInfoLength: Self.startupCheck)
  }

  /// - Parameters:
  ///   - tcpInfoLength: what the start's check reads of the kernel's `TCP_INFO`; nil where there is none to make, as
  ///     on macOS, which reads its send buffer at each look instead.
  init(
    listener: ListenerLabel, allowanceSeconds: Int64, minimumBytesPerSecond: Int64, maximumWaitSeconds: Int64,
    metrics: MetricRegistry, clock: any WallClock, logger: Logger,
    tcpInfoLength: (@Sendable () -> TCPInfoLength)?
  ) {
    self.listener = listener
    self.allowanceSeconds = allowanceSeconds
    self.minimumBytesPerSecond = minimumBytesPerSecond
    self.maximumWaitSeconds = maximumWaitSeconds
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
    let check = tcpInfoLength.map { AcknowledgmentCheck($0()) } ?? .available
    readsAcknowledgments = check == .available
    metrics.set(MetricCatalog.listenerConnectionsWaiting, to: 0, labels: [LabelValue(listener)])
    if var found = check.found {
      found["listener"] = "\(listener.rawValue)"
      logger.warning("listener_write_ack_unavailable", metadata: found)
    }
  }

  #if os(Linux)
    static let startupCheck: (@Sendable () -> TCPInfoLength)? = { kernelTCPInfoLength() }

    /// The length the kernel returns for `TCP_INFO` asked for the bytes through `tcpi_bytes_acked`, on a fresh TCP
    /// socket that is never connected, or the errno of the call that failed. The socket is closed on every path.
    static func kernelTCPInfoLength() -> TCPInfoLength {
      let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
      guard descriptor >= 0 else { return .failed(errno: errno) }
      defer { close(descriptor) }
      var info = [UInt8](repeating: 0, count: AcknowledgmentCheck.tcpInfoBytesNeeded)
      var length = socklen_t(info.count)
      let result = info.withUnsafeMutableBytes {
        getsockopt(descriptor, CInt(IPPROTO_TCP), TCP_INFO, $0.baseAddress, &length)
      }
      guard result == 0 else { return .failed(errno: errno) }
      return .returned(Int(length))
    }
  #else
    static let startupCheck: (@Sendable () -> TCPInfoLength)? = nil
  #endif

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

  /// Counts a wait whose acknowledged bytes could not be read, logged in a window of its own, so that it never hides a
  /// line of either bound.
  func recordAcknowledgmentsUnread() {
    metrics.increment(MetricCatalog.listenerWriteAckUnreadTotal, labels: [LabelValue(listener)])
    guard let suppressed = admit(in: unreadWindow) else { return }
    logger.warning(
      "listener_write_ack_unread",
      metadata: ["listener": "\(listener.rawValue)", "suppressed": "\(suppressed)"])
  }

  private func admit(in window: borrowing Mutex<EventWindow>) -> Int? {
    let now = wholeSeconds(clock.now())
    return window.withLock { $0.admit(listener.rawValue, at: now) }
  }
}

/// What a listener's start reads of the kernel's `TCP_INFO`: the length it returned, or the errno of the call that
/// failed.
enum TCPInfoLength: Equatable, Sendable {
  case returned(Int)
  case failed(errno: Int32)
}

/// What a listener's start found of whether the kernel can say how many bytes of a connection its client has
/// acknowledged: on Linux, whether `TCP_INFO` reaches `tcpi_bytes_acked`.
enum AcknowledgmentCheck: Equatable, Sendable {
  case available
  /// `TCP_INFO` returned fewer bytes than reach the end of `tcpi_bytes_acked`.
  case shortTCPInfo(length: Int)
  case failed(errno: Int32)

  /// The bytes of the kernel's `struct tcp_info` through `tcpi_bytes_acked`, a `__u64` at byte 120
  /// (include/uapi/linux/tcp.h).
  static let tcpInfoBytesNeeded = 128

  init(_ length: TCPInfoLength) {
    switch length {
    case .returned(let length) where length >= Self.tcpInfoBytesNeeded: self = .available
    case .returned(let length): self = .shortTCPInfo(length: length)
    case .failed(let errno): self = .failed(errno: errno)
    }
  }

  /// What it found, for the line it is logged with; nil when the count is available.
  var found: Logger.Metadata? {
    switch self {
    case .available: nil
    case .shortTCPInfo(let length): ["tcp_info_length": "\(length)"]
    case .failed(let errno): ["errno": "\(errno)"]
    }
  }
}

#if os(Linux)
  /// The kernel's `struct tcp_info` through `tcpi_bytes_acked`, its 16th 64-bit word (include/uapi/linux/tcp.h).
  /// Glibc's `tcp_info` stops before it.
  typealias TCPInfoPrefix = InlineArray<16, UInt64>
#endif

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
