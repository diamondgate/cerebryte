import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOEmbedded
import Synchronization
import Testing

@testable import CerebryteScrape

// A listener's bounds on delivering the bytes of a connection's answers, an average rate after an allowance and a cap
// (docs/operations.md, "Connection limits"): first the handler on its own, on an event loop whose time moves only
// when a test moves it, at the listeners' look interval and at another, so the rules are pinned apart from the
// interval; then on a listener's real connections.

/// Stands in for the socket: bytes flushed to it wait in the channel, unsent, until the test lets it take them, as a
/// socket's do while its client reads slowly or not at all. Records each close, and passes it on.
private final class Socket: ChannelOutboundHandler {
  typealias OutboundIn = Any
  typealias OutboundOut = Any

  private var context: ChannelHandlerContext?
  var closes: [CloseMode] = []
  /// The flushes that have reached it.
  private(set) var flushes = 0
  /// Bytes the next flush takes of those written before it, as a socket takes what its buffers have room for; the
  /// rest wait in the channel, unsent.
  var room = 0
  /// Whether the next flush takes bytes, and those written past `room`, to wait once it has.
  private var taking = false
  private var left: [(ByteBuffer, EventLoopPromise<Void>?)] = []

  func handlerAdded(context: ChannelHandlerContext) { self.context = context }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    guard room > 0, case .byteBuffer(var buffer) = unwrapOutboundIn(data) as? IOData else {
      context.write(data, promise: promise)
      return
    }
    taking = true
    let taken = min(room, buffer.readableBytes)
    room -= taken
    buffer.moveReaderIndex(forwardBy: taken)
    guard buffer.readableBytes > 0 else {
      context.write(data, promise: promise)
      return
    }
    // The channel holds every byte until the flush, as a socket's does; the flush then leaves those past `room`.
    context.write(data, promise: nil)
    left.append((buffer, promise))
  }

  func flush(context: ChannelHandlerContext) {
    flushes += 1
    guard taking else { return }
    taking = false
    context.flush()
    for (buffer, promise) in left {
      context.write(wrapOutboundOut(IOData.byteBuffer(buffer)), promise: promise)
    }
    left = []
  }

  /// Sends every byte waiting.
  func take() { context?.flush() }

  func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
    closes.append(mode)
    context.close(mode: mode, promise: promise)
  }
}

/// Stands in for the kernel's count of the bytes of a connection its client has acknowledged, as the bound reads it.
/// Unless a test sets ``acknowledged``, the client acknowledges every byte as the socket takes it.
private final class Kernel {
  /// Bytes acknowledged since the connection opened; nil while every byte taken is acknowledged at once.
  var acknowledged: Int?
  /// Whether the count can be read.
  var readable = true
  /// Each read: the bytes taken the bound gave it, the bytes the channel held unsent as it read, and the flushes
  /// that had reached the socket.
  private(set) var reads: [Read] = []

  struct Read: Equatable {
    let took: Int
    let unsent: Int
    let flushes: Int
  }

  func read(_ channel: any Channel, took: Int, flushes: Int) -> Int? {
    let unsent = (try? channel.syncOptions?.getOption(.bufferedWritableBytes)) ?? -1
    reads.append(Read(took: took, unsent: unsent, flushes: flushes))
    guard readable else { return nil }
    return acknowledged ?? took
  }
}

/// Records the answer waits the bound raises to the handlers after it.
private final class Waits: ChannelInboundHandler {
  typealias InboundIn = Any

  var raised: [AnswerWait] = []

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if let wait = event as? AnswerWait { raised.append(wait) }
    context.fireUserInboundEventTriggered(event)
  }
}

/// The look intervals the rules are pinned at. The listeners' own is taken here as 1 s, never read from the handler,
/// so a handler that looked at another fails; the other divides no whole second, so no rule rests on a look falling
/// on one.
enum Looks: CaseIterable, Sendable {
  case listeners, other

  var interval: TimeAmount { self == .listeners ? .seconds(1) : .milliseconds(300) }

  /// The first look from a wait's start strictly after `time`.
  func first(after time: TimeAmount) -> TimeAmount {
    .nanoseconds((time.nanoseconds / interval.nanoseconds + 1) * interval.nanoseconds)
  }
}

/// The handler behind ``Socket``, counting and logging in `stalls`, looking at the interval `looks` gives, with
/// ``Waits`` after it. Times are from when it is made, which is when each test begins its first wait.
private struct Connection {
  let channel = EmbeddedChannel()
  let socket = Socket()
  let kernel = Kernel()
  let bound: WriteStallBound
  let waits = Waits()
  let start: NIODeadline

  init(stalls: WriteStalls, looks: Looks = .listeners) throws {
    let (kernel, socket) = (kernel, socket)
    let acknowledged = { (channel: any Channel, took: Int) in
      kernel.read(channel, took: took, flushes: socket.flushes)
    }
    bound =
      looks == .listeners
      ? WriteStallBound(stalls: stalls, acknowledged: acknowledged)
      : WriteStallBound(stalls: stalls, lookInterval: looks.interval, acknowledged: acknowledged)
    try channel.pipeline.syncOperations.addHandlers([socket, bound, waits])
    start = channel.embeddedEventLoop.now
  }

  /// Moves time to `time` from the start.
  func at(_ time: TimeAmount) { channel.embeddedEventLoop.advanceTime(to: start + time) }

  /// Writes `count` bytes of an answer and flushes them, as the server's handler does.
  func answer(_ count: Int) {
    channel.writeAndFlush(ByteBuffer(repeating: 0x61, count: count), promise: nil)
  }

  var isOpen: Bool { socket.closes.isEmpty }
}

/// A listener's closings, counted in a registry of their own, logged to a log of their own, with an allowance of
/// 10 s, a rate of 1,000 bytes a second and a cap of 100 s unless given others. Its start checks whether the kernel
/// counts the bytes acknowledged only when given what the check finds (`startup`), so that what a test pins does not
/// rest on the kernel it runs on; the listeners' own check on Linux is ``AcknowledgmentCheck/probe(readingTCPInfo:)``.
private struct Closings {
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let clock = ManualClock(1_700_000_000)
  let log = CapturedLog()
  let stalls: WriteStalls

  init(allowance: Int64 = 10, rate: Int64 = 1_000, cap: Int64 = 100, startup: AcknowledgmentCheck? = nil) {
    let log = self.log
    var check: (@Sendable () -> AcknowledgmentCheck)?
    if let startup { check = { startup } }
    stalls = WriteStalls(
      listener: .scrape, allowanceSeconds: allowance, minimumBytesPerSecond: rate, maximumWaitSeconds: cap,
      metrics: metrics, clock: clock, logger: Logger(label: "test") { _ in log }, acknowledgmentCheck: check)
  }

  var tooSlow: Double? { metrics.value(MetricCatalog.listenerWriteStallClosedTotal, ["listener": "scrape"]) }
  var tooLong: Double? { metrics.value(MetricCatalog.listenerWriteWaitClosedTotal, ["listener": "scrape"]) }
  var waiting: Double? { metrics.value(MetricCatalog.listenerConnectionsWaiting, ["listener": "scrape"]) }
  var unread: Double? { metrics.value(MetricCatalog.listenerWriteAckUnreadTotal, ["listener": "scrape"]) }
}

/// A wait whose bytes sent fall short of the rate past the allowance is closed at the first look after it does, and
/// not a nanosecond before. 2,500 bytes are sent, all early, so they fall short of 1,000 a second past the 10 s
/// allowance once 12.5 s have passed. Bytes all sent and more written between two looks do not end the wait: it
/// counts from its own start.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func aWaitFallingShortOfTheRateIsClosedAtTheFirstLookAfterItDoes(looks: Looks) throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.answer(2_500)
  #expect(closings.waiting == 1)
  connection.at(.milliseconds(150))
  connection.socket.take()
  connection.answer(100)
  let fallsShort = TimeAmount.milliseconds(12_500)
  let closing = looks.first(after: fallsShort)
  connection.at(fallsShort)
  #expect(connection.isOpen)
  connection.at(closing - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(closing)
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
  #expect(closings.tooLong == nil)
  #expect(closings.waiting == 0)
  // The closed connection's handlers are removed, which ends the wait.
  #expect(connection.waits.raised == [.began, .ended])
}

/// The bytes the flush that begins a wait hands the socket are sent within the wait: its count starts before that
/// flush. A socket that takes 18,000 bytes of a 20,000-byte answer at once, then none for far longer than the
/// allowance, as its client reads them out of the buffers, has sent 1,000 bytes a second past the 10 s allowance
/// until 28 s, and is closed at the first look after. Counted from after the flush, it would be closed at the first
/// look past 10 s, as a reader at twice the rate was on Linux, whose kernel took 2.6 MB of a 4 MiB answer at once.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func theBytesTheFlushThatBeginsAWaitSendsCountWithinIt(looks: Looks) throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.socket.room = 18_000
  connection.answer(20_000)
  #expect(closings.waiting == 1)
  let fallsShort = TimeAmount.seconds(28)
  connection.at(fallsShort)
  #expect(connection.isOpen)
  let closing = looks.first(after: fallsShort)
  connection.at(closing - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(closing)
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
}

/// The bytes counted are those the client has acknowledged, not those the kernel took. A wait that begins with an
/// earlier answer's 30,000 bytes taken but not yet acknowledged, and whose own bytes the kernel takes none of, counts
/// the earlier bytes as the client acknowledges them, 1,000 a second for 30 s: it keeps to the rate past the 10 s
/// allowance until 40 s, and is closed at the first look after. Counted as the kernel took them, it would have sent
/// none, and be closed at the first look past 10 s, as a pipelining reader on Linux could be.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func theBytesAcknowledgedCountThoughTheKernelTakesNone(looks: Looks) throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.answer(30_000)
  connection.at(.milliseconds(150))
  connection.socket.take()
  connection.at(looks.interval)
  #expect(closings.waiting == 0)
  connection.kernel.acknowledged = 0

  let start = TimeAmount.seconds(2)
  connection.at(start)
  connection.answer(20_000)
  #expect(closings.waiting == 1)
  for second in 1...30 {
    connection.at(start + .seconds(Int64(second)))
    connection.kernel.acknowledged = 1_000 * second
  }
  let fallsShort = TimeAmount.seconds(40)
  connection.at(start + fallsShort)
  #expect(connection.isOpen)
  let closing = start + looks.first(after: fallsShort)
  connection.at(closing - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(closing)
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
  #expect(closings.unread == nil)
}

/// At the scrape listener's default settings, which are the control API's, a peer that acknowledges nothing during
/// the wait is closed at the first look past the 30 s allowance, though its kernel took 400,000 bytes as the wait
/// began and its earlier answers were acknowledged. Counted as the kernel took them, those bytes would keep it open
/// to 54 s.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func aPeerThatAcknowledgesNothingIsClosedAtTheFirstLookPastTheAllowance(looks: Looks) throws {
  let settings = ScrapeSettings()
  #expect(
    [settings.writeStallSeconds, settings.writeMinBytesPerSecond, settings.writeWaitMaxSeconds]
      == [30, 16_384, 300])
  let closings = Closings(
    allowance: settings.writeStallSeconds, rate: settings.writeMinBytesPerSecond,
    cap: settings.writeWaitMaxSeconds)
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.answer(50_000)
  connection.at(.milliseconds(150))
  connection.socket.take()
  connection.at(looks.interval)
  #expect(closings.waiting == 0)

  let start = TimeAmount.seconds(2)
  connection.at(start)
  connection.kernel.acknowledged = 50_000
  connection.socket.room = 400_000
  connection.answer(1_000_000)
  #expect(closings.waiting == 1)
  let closing = start + looks.first(after: .seconds(settings.writeStallSeconds))
  connection.at(closing - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(closing)
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
  #expect(closings.unread == nil)
}

/// The count a wait starts from is read before the flush that begins it, the bytes taken and those acknowledged back
/// to back, with nothing between: the flush has reached the socket for neither, and the bytes taken are those the
/// channel did not hold unsent as the count was read. Each look reads them back to back too.
@Test(.timeLimit(.minutes(1))) func aWaitsCountIsReadBeforeItsFlushTakenAndAcknowledgedTogether() throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls)
  connection.socket.room = 18_000
  connection.answer(20_000)
  #expect(connection.kernel.reads == [.init(took: 0, unsent: 20_000, flushes: 0)])
  connection.at(.seconds(3))
  #expect(connection.kernel.reads.count == 4)
  #expect(
    connection.kernel.reads.dropFirst().allSatisfy { $0 == .init(took: 18_000, unsent: 2_000, flushes: 1) })
}

/// A fresh connection needs nothing of its own: a count of none acknowledged as its first wait begins is a real
/// reading, and it is held to the rate from there, as any other wait. Its client acknowledging none of the 18,000
/// bytes its kernel took, it is closed at the first look past the 10 s allowance; were none taken for a count that
/// could not be read, those bytes would keep it open to 28 s.
@Test(.timeLimit(.minutes(1))) func aFreshConnectionsCountOfNoneAcknowledgedIsARealReading() throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls)
  connection.kernel.acknowledged = 0
  connection.socket.room = 18_000
  connection.answer(20_000)
  connection.at(.seconds(11) - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(.seconds(11))
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
  #expect(closings.unread == nil)
}

/// Where the count of bytes acknowledged cannot be read, at a wait's start or at a look, the look counts the bytes
/// the kernel took since the wait began: here more than were acknowledged, as the 18,000 the flush took keep the wait
/// open to 28 s, where the client's acknowledging none would close it past 10 s. Each such wait is counted once in
/// `listener_write_ack_unread_total`, however many of its looks cannot read it, and logged as
/// `listener_write_ack_unread` at most once per window.
@Test(.timeLimit(.minutes(1))) func aWaitWhoseAcknowledgmentsCannotBeReadCountsTheBytesTaken() throws {
  let closings = Closings()
  let unreadAtTheStart = try Connection(stalls: closings.stalls)
  unreadAtTheStart.kernel.acknowledged = 0
  unreadAtTheStart.kernel.readable = false
  unreadAtTheStart.socket.room = 18_000
  unreadAtTheStart.answer(20_000)
  #expect(closings.unread == 1)
  unreadAtTheStart.kernel.readable = true
  unreadAtTheStart.at(.seconds(28))
  #expect(unreadAtTheStart.isOpen)
  unreadAtTheStart.at(.seconds(29))
  #expect(unreadAtTheStart.socket.closes == [.all])

  let unreadAtALook = try Connection(stalls: closings.stalls)
  unreadAtALook.kernel.acknowledged = 0
  unreadAtALook.socket.room = 18_000
  unreadAtALook.answer(20_000)
  unreadAtALook.at(.seconds(5))
  #expect(closings.unread == 1)
  unreadAtALook.kernel.readable = false
  unreadAtALook.at(.seconds(28))
  #expect(unreadAtALook.isOpen)
  #expect(closings.unread == 2)
  unreadAtALook.at(.seconds(29))
  #expect(unreadAtALook.socket.closes == [.all])
  #expect(closings.tooSlow == 2)
  #expect(closings.log.lines("listener_write_ack_unread") == [["listener": "scrape", "suppressed": "0"]])
  #expect(closings.log.levels("listener_write_ack_unread") == [.warning])
  #expect(closings.log.lines("listener_write_stall").count == 1)

  closings.clock.advance(by: Double(WriteStalls.logWindowSeconds))
  let next = try Connection(stalls: closings.stalls)
  next.kernel.readable = false
  next.answer(100)
  #expect(closings.unread == 3)
  #expect(closings.log.lines("listener_write_ack_unread").last == ["listener": "scrape", "suppressed": "1"])
}

/// Counting the bytes taken where the bytes acknowledged cannot be read can hold a client harder, as earlier releases
/// did: the bytes taken since a wait began are fewer than those acknowledged by as many as its send buffer drained.
/// A wait that begins with an earlier answer's 30,000 bytes in the buffer, unacknowledged, and whose own bytes the
/// kernel takes none of, is closed at the first look past the 10 s allowance once its count cannot be read, where
/// its client's acknowledging 1,000 bytes a second would keep it open to 40 s.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func aWaitWhoseAcknowledgmentsCannotBeReadCanCloseAPipeliningReader(looks: Looks) throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.answer(30_000)
  connection.at(.milliseconds(150))
  connection.socket.take()
  connection.at(looks.interval)
  connection.kernel.acknowledged = 0

  let start = TimeAmount.seconds(2)
  connection.at(start)
  connection.answer(20_000)
  #expect(closings.unread == nil)
  connection.kernel.readable = false
  let closing = start + looks.first(after: .seconds(10))
  connection.at(closing - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(closing)
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
  #expect(closings.unread == 1)
}

/// A listener whose start finds the kernel cannot be trusted to count the bytes acknowledged reads no count for any
/// wait: each counts the bytes the kernel took, and is counted in `listener_write_ack_unread_total`. The start logs
/// `listener_write_ack_unavailable` once, with why: `TCP_INFO` too short to reach `tcpi_bytes_acked`, a call that
/// failed, a wait that outlasted the check's bound, or a count short of the bytes the check sent and its peer read,
/// as a stack that never sets it reports.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      AcknowledgmentCheck.shortTCPInfo(length: 104),
      ["reason": "tcp_info_short", "tcp_info_length": "104"] as Logger.Metadata
    ),
    (
      AcknowledgmentCheck.failed(call: .socket, errno: 22),
      ["reason": "call_failed", "call": "socket", "errno": "22"] as Logger.Metadata
    ),
    (
      AcknowledgmentCheck.failed(call: .setsockopt, errno: 105),
      ["reason": "call_failed", "call": "setsockopt", "errno": "105"] as Logger.Metadata
    ),
    (
      AcknowledgmentCheck.timedOut(call: .connect),
      ["reason": "timed_out", "call": "connect"] as Logger.Metadata
    ),
    (
      AcknowledgmentCheck.acknowledgedShort(acknowledged: 0, sent: 16_384),
      ["reason": "acknowledged_short", "acknowledged": "0", "sent": "16384"] as Logger.Metadata
    ),
  ])
func aStartThatCannotReadTheKernelsAcknowledgmentsCountsTheBytesTaken(
  startup: AcknowledgmentCheck, found: Logger.Metadata
) throws {
  let closings = Closings(startup: startup)
  #expect(
    closings.log.lines("listener_write_ack_unavailable")
      == [found.merging(["listener": "scrape"]) { found, _ in found }])
  #expect(closings.log.levels("listener_write_ack_unavailable") == [.warning])
  for _ in 1...2 {
    let connection = try Connection(stalls: closings.stalls)
    connection.kernel.acknowledged = 0
    connection.socket.room = 18_000
    connection.answer(20_000)
    connection.at(.seconds(28))
    #expect(connection.isOpen)
    connection.at(.seconds(29))
    #expect(connection.socket.closes == [.all])
    #expect(connection.kernel.reads.isEmpty)
  }
  #expect(closings.unread == 2)
  #expect(closings.log.lines("listener_write_ack_unavailable").count == 1)
}

/// A start whose check passes logs nothing, and its waits read the bytes acknowledged: a client acknowledging none of
/// the 18,000 bytes its kernel took is closed at the first look past the 10 s allowance.
@Test(.timeLimit(.minutes(1))) func aStartWhoseCheckPassesReadsTheKernelsAcknowledgments() throws {
  let closings = Closings(startup: .available)
  #expect(closings.log.lines("listener_write_ack_unavailable").isEmpty)
  let connection = try Connection(stalls: closings.stalls)
  connection.kernel.acknowledged = 0
  connection.socket.room = 18_000
  connection.answer(20_000)
  #expect(connection.kernel.reads.count == 1)
  connection.at(.seconds(11) - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(.seconds(11))
  #expect(connection.socket.closes == [.all])
  #expect(closings.unread == nil)
}

/// The start's check reads `TCP_INFO` as far as `tcpi_bytes_acked`, the 128 bytes to its end, and not one fewer.
@Test(.timeLimit(.minutes(1))) func theStartsCheckNeedsTCPInfoThroughTheBytesAcknowledged() {
  #expect(AcknowledgmentCheck.tcpInfoBytesNeeded == 128)
  #expect(AcknowledgmentCheck.reachesBytesAcknowledged(tcpInfoLength: 128))
  #expect(AcknowledgmentCheck.reachesBytesAcknowledged(tcpInfoLength: 280))
  #expect(!AcknowledgmentCheck.reachesBytesAcknowledged(tcpInfoLength: 127))
  #expect(!AcknowledgmentCheck.reachesBytesAcknowledged(tcpInfoLength: 0))
}

/// The start's check passes once the kernel counts every byte it sent, 16 KiB, as acknowledged, and not one fewer.
/// 16 KiB is well inside the window an unread receiver advertises at every kernel default, about half its receive
/// buffer, and the check sets that buffer to 256 KiB on the listener whose pending connection receives them.
@Test(.timeLimit(.minutes(1))) func theStartsCheckNeedsEveryByteItSentAcknowledged() {
  #expect(AcknowledgmentCheck.probeBytes == 16 << 10)
  #expect(AcknowledgmentCheck.probeReceiveBufferBytes == 256 << 10)
  #expect(AcknowledgmentCheck.probeBound == .seconds(1))
  #expect(AcknowledgmentCheck(acknowledged: 16_384, sent: 16_384) == .available)
  #expect(AcknowledgmentCheck(acknowledged: 16_385, sent: 16_384) == .available)
  #expect(
    AcknowledgmentCheck(acknowledged: 16_383, sent: 16_384)
      == .acknowledgedShort(acknowledged: 16_383, sent: 16_384))
  #expect(
    AcknowledgmentCheck(acknowledged: 0, sent: 16_384) == .acknowledgedShort(acknowledged: 0, sent: 16_384))
}

/// On macOS the bytes acknowledged are those the kernel took less those its send buffer still holds, `SO_NWRITE`:
/// none held is a real reading of every byte acknowledged, and a buffer below none or above the bytes taken cannot
/// be one.
@Test(.timeLimit(.minutes(1))) func theSendBufferMustHoldNoMoreThanTheKernelTook() {
  #expect(WriteStallBound.acknowledged(took: 100, queued: 0) == 100)
  #expect(WriteStallBound.acknowledged(took: 100, queued: 40) == 60)
  #expect(WriteStallBound.acknowledged(took: 100, queued: 100) == 0)
  #expect(WriteStallBound.acknowledged(took: 0, queued: 0) == 0)
  #expect(WriteStallBound.acknowledged(took: 100, queued: 101) == nil)
  #expect(WriteStallBound.acknowledged(took: 100, queued: -1) == nil)
}

#if os(Linux)
  /// The kernel the tests run on counts the bytes it sent on a loopback connection as its peer acknowledges them,
  /// read through `TCP_INFO` as the type the listener reads.
  @Test(.timeLimit(.minutes(1))) func thisKernelCountsTheBytesAcknowledged() {
    #expect(MemoryLayout<TCPInfoPrefix>.size == AcknowledgmentCheck.tcpInfoBytesNeeded)
    #expect(AcknowledgmentCheck.probe() == .available)
  }

  /// A kernel that never counts a byte acknowledged, as a stack that leaves `tcpi_bytes_acked` unset, fails the check
  /// once its bound has passed, and not much later: the listener's start waits no longer.
  @Test(.timeLimit(.minutes(1))) func aKernelThatCountsNoneAcknowledgedFailsTheCheckAtItsBound() {
    let started = ContinuousClock.now
    let check = AcknowledgmentCheck.probe { _ in .read(length: 128, acknowledged: 0) }
    let took = ContinuousClock.now - started
    #expect(check == .acknowledgedShort(acknowledged: 0, sent: AcknowledgmentCheck.probeBytes))
    #expect(took >= AcknowledgmentCheck.probeBound)
    #expect(took < AcknowledgmentCheck.probeBound + .seconds(2))
  }

  /// A `TCP_INFO` too short to reach `tcpi_bytes_acked`, or one that cannot be read, fails the check at once.
  @Test(.timeLimit(.minutes(1))) func aTCPInfoThatCannotReachTheBytesAcknowledgedFailsTheCheck() {
    let started = ContinuousClock.now
    #expect(
      AcknowledgmentCheck.probe { _ in .read(length: 104, acknowledged: 0) } == .shortTCPInfo(length: 104))
    #expect(AcknowledgmentCheck.probe { _ in .failed(errno: 22) } == .failed(call: .getsockopt, errno: 22))
    #expect(ContinuousClock.now - started < AcknowledgmentCheck.probeBound)
  }
#endif

/// Bytes sent that keep to the rate exactly are not short of it: 3,000 bytes at 13 s, 3 s past the allowance, keep
/// the connection open at that look, and it is closed at the next.
@Test(.timeLimit(.minutes(1))) func aWaitAtTheRateExactlyIsNotClosed() throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls)
  connection.answer(3_000)
  connection.at(.milliseconds(150))
  connection.socket.take()
  connection.answer(100)
  connection.at(.seconds(13))
  #expect(connection.isOpen)
  connection.at(.seconds(14) - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(.seconds(14))
  #expect(connection.socket.closes == [.all])
}

/// A client that pipelines its requests and reads every answer at the rate, so that bytes always wait, is never
/// short of the rate, and is closed at the cap, looked at exactly then whatever the interval, and not a nanosecond
/// before. The closing is counted apart from the rate's.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func aPipeliningReaderAtTheRateIsClosedAtTheCap(looks: Looks) throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.answer(100)
  // 100 bytes taken each 100 ms, between the looks, and as many more answered: 1,000 a second, from the start.
  for step in 0..<1_000 {
    connection.at(.milliseconds(50 + 100 * Int64(step)))
    connection.socket.take()
    connection.answer(100)
  }
  connection.at(.seconds(100) - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(.seconds(100))
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooLong == 1)
  #expect(closings.tooSlow == nil)
  #expect(closings.waiting == 0)
  #expect(
    closings.log.lines("listener_write_wait") == [
      ["listener": "scrape", "write_wait_max_seconds": "100", "suppressed": "0"]
    ])
}

/// A wait ends at the first look that finds no byte unsent, and is forgotten: the next begins at its own start, with
/// a count of its own and the whole allowance. The first wait here sent 50,000 bytes, which carried over would keep
/// the next open to 80 s; the next, begun at 20 s with none sent, is closed at the first look past 30 s.
@Test(.timeLimit(.minutes(1)), arguments: Looks.allCases)
func aWaitEndsOnceNothingWaitsAndTheNextBeginsAfresh(looks: Looks) throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls, looks: looks)
  connection.answer(50_000)
  connection.at(.milliseconds(150))
  connection.socket.take()
  #expect(closings.waiting == 1)
  connection.at(looks.interval - .nanoseconds(1))
  #expect(connection.waits.raised == [.began])
  connection.at(looks.interval)
  #expect(connection.waits.raised == [.began, .ended])
  #expect(closings.waiting == 0)

  connection.at(.seconds(20))
  connection.answer(100)
  #expect(connection.waits.raised == [.began, .ended, .began])
  #expect(closings.waiting == 1)
  let closing = .seconds(20) + looks.first(after: .seconds(10))
  connection.at(closing - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.at(closing)
  #expect(connection.socket.closes == [.all])
  #expect(closings.tooSlow == 1)
}

/// A bound removed during a wait ends it for the handlers after it, so none that stood down for it, as the idle
/// bound does, is left down; and it is no longer counted waiting. One removed with nothing waiting raises nothing.
@Test(.timeLimit(.minutes(1))) func aBoundRemovedDuringAWaitEndsIt() throws {
  let closings = Closings()
  let waiting = try Connection(stalls: closings.stalls)
  waiting.answer(100)
  #expect(waiting.waits.raised == [.began])
  try waiting.channel.pipeline.syncOperations.removeHandler(waiting.bound).wait()
  #expect(waiting.waits.raised == [.began, .ended])
  #expect(closings.waiting == 0)

  let idle = try Connection(stalls: closings.stalls)
  try idle.channel.pipeline.syncOperations.removeHandler(idle.bound).wait()
  #expect(idle.waits.raised.isEmpty)
}

/// Each closing is counted; one line of each bound is logged per window, with those not logged since the last.
@Test(.timeLimit(.minutes(1))) func eachBoundsClosingsAreCountedAndLoggedOncePerWindow() throws {
  let closings = Closings()
  for _ in 1...2 {
    let connection = try Connection(stalls: closings.stalls)
    connection.answer(100)
    connection.at(.seconds(11))
    #expect(connection.socket.closes == [.all])
  }
  #expect(closings.tooSlow == 2)
  let rateLine: Logger.Metadata = [
    "listener": "scrape", "write_stall_seconds": "10", "write_min_bytes_per_second": "1000",
    "suppressed": "0",
  ]
  #expect(closings.log.lines("listener_write_stall") == [rateLine])
  #expect(closings.log.levels("listener_write_stall") == [.warning])

  // A rate of a byte a second holds the 100 bytes sent past the 30 s cap, so the cap closes these.
  let capped = Closings(allowance: 10, rate: 1, cap: 30)
  for _ in 1...2 {
    let connection = try Connection(stalls: capped.stalls)
    connection.answer(100)
    connection.at(.milliseconds(150))
    connection.socket.take()
    connection.answer(100)
    connection.at(.seconds(30))
    #expect(connection.socket.closes == [.all])
  }
  #expect(capped.tooLong == 2)
  #expect(capped.log.lines("listener_write_wait").count == 1)
  #expect(capped.log.levels("listener_write_wait") == [.warning])

  for closings in [closings, capped] {
    closings.clock.advance(by: Double(WriteStalls.logWindowSeconds))
    let next = try Connection(stalls: closings.stalls)
    next.answer(100)
    next.at(.milliseconds(150))
    next.socket.take()
    next.answer(100)
    next.at(.seconds(30))
    #expect(next.socket.closes == [.all])
  }
  #expect(closings.tooSlow == 3)
  #expect(closings.log.lines("listener_write_stall").last?["suppressed"] == "1")
  #expect(capped.tooLong == 3)
  #expect(
    capped.log.lines("listener_write_wait").last == [
      "listener": "scrape", "write_wait_max_seconds": "30", "suppressed": "1",
    ])
}

/// A connection whose bytes are all sent before each look is never closed by the bounds, however long it lasts with
/// nothing written after, and is not counted waiting once a look finds nothing unsent.
@Test(.timeLimit(.minutes(1))) func aConnectionWithNothingWaitingIsNotClosed() throws {
  let closings = Closings()
  let connection = try Connection(stalls: closings.stalls)
  for second in 0..<10 {
    connection.at(.seconds(Int64(second)) + .milliseconds(500))
    connection.answer(100)
    connection.socket.take()
  }
  connection.at(.hours(1))
  #expect(connection.isOpen)
  #expect(closings.waiting == 0)
}

/// The cap a listener starts with must hold the largest answer, 4 MiB, at its rate after its allowance: the shortest
/// that does is the allowance and the whole seconds the answer takes, rounded up. The refusal names every figure.
@Test(.timeLimit(.minutes(1))) func theCapMustHoldTheLargestAnswerAtTheRate() throws {
  #expect(WaitCapTooShort.largestAnswerBytes == 4_194_304)
  func check(cap: Int64, rate: Int64, allowance: Int64) throws(WaitCapTooShort) {
    try WaitCapTooShort.check(
      cap: .init(setting: "cap", value: cap), rate: .init(setting: "rate", value: rate),
      allowance: .init(setting: "allowance", value: allowance))
  }
  // 4 MiB at 16 KiB a second is 256 s.
  try check(cap: 286, rate: 16 << 10, allowance: 30)
  let refusal = try #require(throws: WaitCapTooShort.self) {
    try check(cap: 285, rate: 16 << 10, allowance: 30)
  }
  #expect(refusal.needed == 286)
  #expect(
    refusal.description
      == "cap is 285, shorter than a 4 MiB answer takes at rate 16384 after allowance 30, so a client reading at "
      + "the rate would be closed: it must be at least 286. Raise it, raise rate, or lower allowance")
  // 4 MiB at 3,000 bytes a second is 1,398.1 s, rounded up.
  try check(cap: 1_400, rate: 3_000, allowance: 1)
  #expect(throws: WaitCapTooShort.self) { try check(cap: 1_399, rate: 3_000, allowance: 1) }
}

/// The scrape listener's bounds are its settings', each to its own bound.
@Test(.timeLimit(.minutes(1))) func theScrapeListenersBoundsAreItsSettings() {
  var settings = ScrapeSettings()
  settings.writeStallSeconds = 7
  settings.writeMinBytesPerSecond = 4_096
  settings.writeWaitMaxSeconds = 600
  let closings = Closings()
  let stalls = settings.writeStalls(
    listener: .scrape, metrics: closings.metrics, clock: closings.clock, logger: Logger(label: "test"))
  #expect(stalls.listener == .scrape)
  #expect(
    [stalls.allowanceSeconds, stalls.minimumBytesPerSecond, stalls.maximumWaitSeconds] == [7, 4_096, 600])
}

// MARK: - A listener's connections

/// The largest answer a caller without a key can draw from the coordinator: an enrollment response.
private let largeAnswer = 4 << 20

/// A listener serving `GET /large`, `size` bytes, and `GET /first`, `first` bytes, built as the listeners are, its
/// sockets as theirs, with the bounds `closings` gives and an idle bound of a minute; run for `body` with its port.
private func servingLarge(
  _ closings: Closings, size: Int = largeAnswer, first: Int = 0, _ body: (_ port: Int) async throws -> Void
) async throws {
  let router = Router()
  router.get("/large") { _, _ in ByteBuffer(repeating: 0x61, count: size) }
  router.get("/first") { _, _ in ByteBuffer(repeating: 0x62, count: first) }
  let log = closings.log
  let logger = Logger(label: "test") { _ in log }
  let listening = Mutex<Int?>(nil)
  let application = Application(
    router: router,
    server: HTTPServerBuilder { responder in
      ClosingUnservedConnections(
        base: ClosingStalledConnections(
          base: HTTP1Channel(responder: responder, configuration: .init(idleTimeout: .seconds(60))),
          stalls: closings.stalls),
        unserved: UnservedConnections(
          listener: .scrape, metrics: closings.metrics, clock: closings.clock, logger: logger))
    },
    configuration: .init(
      address: .hostname("127.0.0.1", port: 0),
      availableConnectionsDelegate: ConnectionLimit(
        listener: .scrape, maximum: 8, metrics: closings.metrics, clock: closings.clock, logger: logger)),
    onServerRunning: { channel in listening.withLock { $0 = channel.localAddress?.port } },
    logger: logger)
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listening.withLock { $0 } != nil }
  try await body(try #require(listening.withLock { $0 }))
  running.cancel()
  try await value(of: running)
}

/// The bytes of the body of the one answer `received` holds, past its head; nil before its head has all arrived.
private func bodyCount(of received: [UInt8]) -> Int? {
  let separator = Array("\r\n\r\n".utf8)
  guard let end = received.indices.first(where: { received[$0...].starts(with: separator) }) else {
    return nil
  }
  return received.count - end - separator.count
}

/// What a reader made of a connection: the bytes it received, how the connection ended, and how long after the
/// request it first saw the closing counted, if it did.
private struct Reading: Sendable {
  var bytes: [UInt8] = []
  var ending = RawConnection.Received.Ending.open
  var closedAfter: Duration?
}

/// The pace of ``readAtItsPace(_:answer:since:closed:)``, 512 KiB a second.
private let readerBytesPerSecond: Int64 = 512 << 10

/// Reads `connection` at ``readerBytesPerSecond`` on average from `requested`, the measure the rate rule takes,
/// until it holds the whole answer of `answer` bytes or the listener ends it: by any moment it has read no more than
/// the pace allows, and it reads what has arrived as soon as the pace allows it. A reader that read a fixed amount
/// per fixed sleep would fall behind its pace by every short read and every late wake, as one did on Linux. Once
/// `closed` holds, it reads at once what is left, so it holds every byte the listener sent. It runs on a thread of
/// its own, sleeping with blocking calls: a starved cooperative pool would pause a task past the listener's
/// allowance, and the client would no longer read at its pace.
private func readAtItsPace(
  _ connection: RawConnection, answer: Int, since requested: ContinuousClock.Instant,
  closed: @escaping @Sendable () -> Bool
) async throws -> Reading {
  try await withCheckedThrowingContinuation { continuation in
    Thread.detachNewThread {
      continuation.resume(
        with: Result {
          var reading = Reading()
          while bodyCount(of: reading.bytes).map({ $0 < answer }) ?? true, reading.ending == .open {
            let elapsed = ContinuousClock.now - requested
            guard elapsed < testWaitLimit else { throw StillOpen() }
            if reading.closedAfter == nil, closed() { reading.closedAfter = elapsed }
            let allowed = paced(elapsed) - reading.bytes.count
            guard reading.closedAfter != nil || allowed > 0 else {
              Thread.sleep(forTimeInterval: 0.005)
              continue
            }
            let read =
              reading.closedAfter == nil
              ? connection.read(atMost: min(allowed, 64 << 10)) : connection.drain()
            reading.bytes += read.bytes
            reading.ending = read.ending
            if read.bytes.isEmpty { Thread.sleep(forTimeInterval: 0.001) }
          }
          return reading
        })
    }
  }
}

/// The bytes ``readAtItsPace(_:answer:since:closed:)`` may have read `elapsed` after the request.
private func paced(_ elapsed: Duration) -> Int {
  let (seconds, attoseconds) = elapsed.components
  return Int(
    readerBytesPerSecond * seconds + readerBytesPerSecond * (attoseconds / 1_000_000_000) / 1_000_000_000)
}

/// A client reading a large answer at twice the rate gets all of it, over several allowances, whatever steps its
/// kernel and the listener's buffer bytes in: a byte counts once the client's TCP acknowledges it, which is never
/// after the client reads it, and the wait counts the bytes acknowledged as the flush that begins it sends them, so
/// the bytes counted since the wait began never fall behind the client. On Linux too, where the progress rule this
/// replaced closed such a reader partway, and so did a count begun after that flush, once the kernel had taken 2.6 MB
/// at once.
@Test(.timeLimit(.minutes(1))) func aReaderAtTwiceTheRateGetsALargeAnswerWhole() async throws {
  let closings = Closings(allowance: 1, rate: readerBytesPerSecond / 2, cap: 60)
  try await servingLarge(closings) { port in
    let connection = try RawConnection(port: port)
    #expect(try await connection.write("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    let requested = ContinuousClock.now
    let reading = try await readAtItsPace(connection, answer: largeAnswer, since: requested) { false }
    #expect(reading.ending == .open)
    #expect(bodyCount(of: reading.bytes) == largeAnswer)
    #expect(ContinuousClock.now - requested > .seconds(4 * closings.stalls.allowanceSeconds))
  }
  #expect(closings.tooSlow == nil)
  #expect(closings.tooLong == nil)
}

/// A client reading at half the rate is closed partway, at the rate, within what the rule allows: not before the
/// allowance has passed since its request, and by the first look once the allowance and every byte it received, at
/// the rate, have passed. The bytes it received are at least those acknowledged since the wait began, so that is a
/// bound whatever the buffers held; it is given 2 s more for the listener's loop and the reader's own pace. The answer is
/// large enough that the listener's kernel cannot have taken all of it first; a small receive buffer keeps the
/// client's kernel from taking much on Linux, where it would honor it.
@Test(.timeLimit(.minutes(1))) func aReaderAtHalfTheRateIsClosedWithinItsBounds() async throws {
  let closings = Closings(allowance: 1, rate: readerBytesPerSecond * 2, cap: 60)
  let answer = 16 << 20
  var reading = Reading()
  try await servingLarge(closings, size: answer) { port in
    let connection = try RawConnection(port: port, receiveBufferBytes: 32 << 10)
    #expect(try await connection.write("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    let metrics = closings.metrics
    reading = try await readAtItsPace(connection, answer: answer, since: .now) {
      metrics.value(MetricCatalog.listenerWriteStallClosedTotal, ["listener": "scrape"]) != nil
    }
  }
  #expect(reading.ending == .closed)
  #expect(try #require(bodyCount(of: reading.bytes)) < answer)
  let closedAfter = try #require(reading.closedAfter)
  #expect(closedAfter > .seconds(closings.stalls.allowanceSeconds))
  let bound =
    Duration.seconds(closings.stalls.allowanceSeconds)
    + .seconds(Double(reading.bytes.count) / Double(closings.stalls.minimumBytesPerSecond))
    + .nanoseconds(WriteStallBound.lookInterval.nanoseconds) + .seconds(2)
  #expect(closedAfter <= bound, "closed \(closedAfter) after the request, past \(bound)")
  #expect(closings.tooSlow == 1)
  #expect(closings.tooLong == nil)
}

/// A client that stops reading partway through a large answer, with no other request sent, is closed by the rate,
/// long before the idle bound, and the closing is counted. There is no lower bound on when beyond the allowance: the
/// bytes sent can run ahead of what the client reads, as it goes on reading what its own buffer holds.
/// `aWaitFallingShortOfTheRateIsClosedAtTheFirstLookAfterItDoes` pins the rule itself, on virtual time.
@Test(.timeLimit(.minutes(1))) func aReaderThatStopsPartwayIsClosedByTheRate() async throws {
  let closings = Closings(allowance: 1, rate: 1 << 20, cap: 60)
  try await servingLarge(closings) { port in
    let connection = try RawConnection(port: port, receiveBufferBytes: 32 << 10)
    #expect(try await connection.write("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    let partway = try await connection.receive(within: testWaitLimit) { $0.count >= 100 << 10 }
    #expect(partway.ending == .open)
    try await eventually(timeout: .seconds(10)) {
      closings.metrics.value(MetricCatalog.listenerConnections, ["listener": "scrape"]) == 0
    }
  }
  #expect(closings.tooSlow == 1)
}

/// A client that stops reading as its wait begins is closed once the bytes its kernel acknowledged fall short: by the
/// first look after the allowance and those bytes, at the rate, have passed. Its kernel acknowledged no more than it
/// received, which it holds unread as it is closed, so that is a bound; it is given 2 s more for the listener's loop.
/// Counted as the listener's kernel took them, the bytes queued in the listener's socket would keep it open longer:
/// about 350 KB more on macOS, 5 s at this rate, and 2.5 MB more on Linux. Its receive buffer is set to 256 KiB, and
/// the answer is 16 MiB, so that the buffers of both kernels cannot take all of it, which would end the wait unclosed.
/// On macOS loopback the client's kernel held about 1.18 MB unread with its buffer unset, and about 540 KB with it
/// set; with a 4 MiB answer and the buffer unset, the test once went unclosed for 50 s in a loaded run.
@Test(.timeLimit(.minutes(1))) func aClientThatStopsReadingIsClosedOnceWhatItsKernelAcknowledgedFallsShort()
  async throws
{
  let closings = Closings(allowance: 1, rate: 64 << 10, cap: 60)
  try await servingLarge(closings, size: 16 << 20) { port in
    let connection = try RawConnection(port: port, receiveBufferBytes: 256 << 10)
    #expect(try await connection.write("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    let requested = ContinuousClock.now
    try await eventually(timeout: .seconds(50)) {
      closings.metrics.value(MetricCatalog.listenerWriteStallClosedTotal, ["listener": "scrape"]) != nil
    }
    let closedAfter = ContinuousClock.now - requested
    let received = try #require(connection.unread)
    let bound =
      Duration.seconds(closings.stalls.allowanceSeconds)
      + .seconds(Double(received) / Double(closings.stalls.minimumBytesPerSecond))
      + .nanoseconds(WriteStallBound.lookInterval.nanoseconds) + .seconds(2)
    #expect(closedAfter <= bound, "closed \(closedAfter) after the request, past \(bound)")
  }
  #expect(closings.unread == nil)
}

/// A client that pipelines its requests and reads every answer above the rate gets them whole, though the second
/// begins its wait with twice the rate × the allowance still buffered: the first answer, 256 KiB, which the kernel
/// takes whole on macOS and Linux alike, so that no wait begins for it. Its bytes count as the client acknowledges
/// them.
@Test(.timeLimit(.minutes(1))) func aPipeliningReaderAboveTheRateGetsItsAnswersWhole() async throws {
  let closings = Closings(allowance: 1, rate: readerBytesPerSecond / 4, cap: 60)
  let first = 256 << 10
  #expect(first == 2 * Int(closings.stalls.minimumBytesPerSecond * closings.stalls.allowanceSeconds))
  try await servingLarge(closings, first: first) { port in
    let connection = try RawConnection(port: port)
    let request = { (path: String) in "GET \(path) HTTP/1.1\r\nHost: localhost\r\n\r\n" }
    #expect(try await connection.write(request("/first") + request("/large")))
    let reading = try await readAtItsPace(connection, answer: first + largeAnswer, since: .now) { false }
    #expect(reading.ending == .open)
    #expect(try #require(bodyCount(of: reading.bytes)) >= first + largeAnswer)
  }
  #expect(closings.tooSlow == nil)
  #expect(closings.tooLong == nil)
}

/// The scrape listener has the bounds too, as its settings give them: a scraper that sends scrapes back to back and
/// reads none of the answers is closed once they fall short of the rate. The closing is counted and logged.
@Test(.timeLimit(.minutes(1))) func aScraperThatPipelinesAndReadsNothingIsClosedOnceItsAnswersFallShort()
  async throws
{
  let scene = try Scene()
  var settings = ScrapeSettings()
  settings.writeStallSeconds = 2
  settings.writeMinBytesPerSecond = 1 << 20
  let listener = ["listener": "scrape"]
  let listening = Mutex<Int?>(nil)
  let application = try scene.application(settings: settings) { port in listening.withLock { $0 = port } }
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listening.withLock { $0 } != nil }
  let connection = try RawConnection(
    port: try #require(listening.withLock { $0 }), receiveBufferBytes: 4 << 10)
  let scrapes = String(
    repeating: "GET /metrics HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(scene.token)\r\n\r\n",
    count: 100_000)
  _ = try await connection.sendWhileTaken(scrapes, untilStalledFor: .milliseconds(500))
  try await eventually(timeout: .seconds(10)) {
    scene.metrics.value(MetricCatalog.listenerConnections, listener) == 0
  }
  #expect(scene.metrics.value(MetricCatalog.listenerWriteStallClosedTotal, listener) == 1)
  #expect(
    scene.log.lines("listener_write_stall") == [
      [
        "listener": "scrape", "write_stall_seconds": "2", "write_min_bytes_per_second": "1048576",
        "suppressed": "0",
      ]
    ])
  running.cancel()
  try await value(of: running)
}
