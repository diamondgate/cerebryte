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
  let bound: WriteStallBound
  let waits = Waits()
  let start: NIODeadline

  init(stalls: WriteStalls, looks: Looks = .listeners) throws {
    bound =
      looks == .listeners
      ? WriteStallBound(stalls: stalls) : WriteStallBound(stalls: stalls, lookInterval: looks.interval)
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
/// 10 s, a rate of 1,000 bytes a second and a cap of 100 s unless given others.
private struct Closings {
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let clock = ManualClock(1_700_000_000)
  let log = CapturedLog()
  let stalls: WriteStalls

  init(allowance: Int64 = 10, rate: Int64 = 1_000, cap: Int64 = 100) {
    let log = self.log
    stalls = WriteStalls(
      listener: .scrape, allowanceSeconds: allowance, minimumBytesPerSecond: rate, maximumWaitSeconds: cap,
      metrics: metrics, clock: clock, logger: Logger(label: "test") { _ in log })
  }

  var tooSlow: Double? { metrics.value(MetricCatalog.listenerWriteStallClosedTotal, ["listener": "scrape"]) }
  var tooLong: Double? { metrics.value(MetricCatalog.listenerWriteWaitClosedTotal, ["listener": "scrape"]) }
  var waiting: Double? { metrics.value(MetricCatalog.listenerConnectionsWaiting, ["listener": "scrape"]) }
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

/// A listener serving `GET /large`, `size` bytes, built as the listeners are, its sockets as theirs, with the bounds
/// `closings` gives and an idle bound of a minute; run for `body` with its port.
private func servingLarge(
  _ closings: Closings, size: Int = largeAnswer, _ body: (_ port: Int) async throws -> Void
) async throws {
  let router = Router()
  router.get("/large") { _, _ in ByteBuffer(repeating: 0x61, count: size) }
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
/// kernel and the listener's buffer bytes in: a byte counts as sent once the listener's kernel takes it, which is
/// never after the client reads it, and the wait counts the bytes the flush that begins it sends, so the bytes sent
/// since the wait began never fall behind the client. On Linux too, where the progress rule this replaced closed
/// such a reader partway, and so did a count begun after that flush, once the kernel had taken 2.6 MB at once.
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
/// the rate, have passed. The bytes it received are at least those sent since the wait began, so that is a bound
/// whatever the buffers held; it is given 2 s more for the listener's loop and the reader's own pace. The answer is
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
