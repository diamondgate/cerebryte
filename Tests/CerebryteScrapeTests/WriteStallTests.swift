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

// A listener's bound on how long the bytes of a connection's answers may wait with none of them sent
// (docs/operations.md, "Connection limits"): first the handler on its own, on an event loop whose time moves only when
// a test moves it, then on a listener's real connections.

/// Stands in for the socket: bytes flushed to it wait in the channel, unsent, until the test lets it take them, as a
/// socket's do once its client stops reading. Records each close, and passes it on.
private final class Socket: ChannelOutboundHandler {
  typealias OutboundIn = Any

  private var context: ChannelHandlerContext?
  var closes: [CloseMode] = []

  func handlerAdded(context: ChannelHandlerContext) { self.context = context }

  func flush(context: ChannelHandlerContext) {}

  /// Sends every byte waiting.
  func take() { context?.flush() }

  func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
    closes.append(mode)
    context.close(mode: mode, promise: promise)
  }
}

/// The handler with a 10 s bound, behind ``Socket``, counting and logging in `stalls`.
private struct Connection {
  static let seconds: Int64 = 10

  let channel = EmbeddedChannel()
  let socket = Socket()

  init(stalls: WriteStalls) throws {
    try channel.pipeline.syncOperations.addHandlers([socket, WriteStallBound(stalls: stalls)])
  }

  init() throws { try self.init(stalls: Closings().stalls) }

  func advance(by amount: TimeAmount) { channel.embeddedEventLoop.advanceTime(by: amount) }

  /// Writes `count` bytes of an answer and flushes them, as the server's handler does.
  func answer(_ count: Int = 100) {
    channel.writeAndFlush(ByteBuffer(repeating: 0x61, count: count), promise: nil)
  }
}

/// A listener's closings, counted in a registry of their own, logged to a log of their own.
private struct Closings {
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let clock = ManualClock(1_700_000_000)
  let log = CapturedLog()
  let stalls: WriteStalls

  init(seconds: Int64 = Connection.seconds) {
    let log = self.log
    stalls = WriteStalls(
      listener: .scrape, seconds: seconds, metrics: metrics, clock: clock,
      logger: Logger(label: "test") { _ in log })
  }

  var closed: Double? { metrics.value(MetricCatalog.listenerWriteStallClosedTotal, ["listener": "scrape"]) }
}

/// Bytes waiting with none of them sent close the connection at the bound, and not a nanosecond before. Each closing
/// is counted; one is logged per window, with those not logged since the last.
@Test(.timeLimit(.minutes(1))) func bytesWaitingWithNoneSentCloseTheirConnectionAtTheBound() throws {
  let closings = Closings()
  let connections = try [Connection(stalls: closings.stalls), Connection(stalls: closings.stalls)]
  for connection in connections {
    connection.answer()
    connection.advance(by: .seconds(Connection.seconds) - .nanoseconds(1))
    #expect(connection.socket.closes.isEmpty)
    connection.advance(by: .nanoseconds(1))
    #expect(connection.socket.closes == [.all])
  }
  #expect(closings.closed == 2)
  #expect(
    closings.log.lines("listener_write_stall") == [
      ["listener": "scrape", "write_stall_seconds": "10", "suppressed": "0"]
    ])

  closings.clock.advance(by: Double(WriteStalls.logWindowSeconds))
  let next = try Connection(stalls: closings.stalls)
  next.answer()
  next.advance(by: .seconds(Connection.seconds))
  #expect(next.socket.closes == [.all])
  #expect(closings.closed == 3)
  #expect(
    closings.log.lines("listener_write_stall").last == [
      "listener": "scrape", "write_stall_seconds": "10", "suppressed": "1",
    ])
}

/// A client whose socket takes some bytes between looks keeps its connection: each look that finds more bytes sent
/// restarts the bound, though more keep waiting. Once nothing more is sent, the connection is closed the bound after
/// the last look that found some.
@Test(.timeLimit(.minutes(1))) func bytesSentBetweenLooksKeepTheConnectionPastTheBound() throws {
  let connection = try Connection()
  connection.answer()
  for _ in 1...(3 * Connection.seconds) {
    connection.socket.take()
    connection.answer()
    connection.advance(by: WriteStallBound.lookInterval)
  }
  #expect(connection.socket.closes.isEmpty)
  connection.advance(by: .seconds(Connection.seconds) - .nanoseconds(1))
  #expect(connection.socket.closes.isEmpty)
  connection.advance(by: .nanoseconds(1))
  #expect(connection.socket.closes == [.all])
}

/// Once every byte has been sent the wait is over: bytes that wait later have the whole bound again.
@Test(.timeLimit(.minutes(1))) func bytesAllSentEndTheWait() throws {
  let connection = try Connection()
  connection.answer()
  connection.advance(by: .seconds(Connection.seconds) - .nanoseconds(1))
  connection.socket.take()
  connection.advance(by: .seconds(60))
  #expect(connection.socket.closes.isEmpty)

  connection.answer()
  connection.advance(by: .seconds(Connection.seconds) - .nanoseconds(1))
  #expect(connection.socket.closes.isEmpty)
  connection.advance(by: .nanoseconds(1))
  #expect(connection.socket.closes == [.all])
}

/// A connection whose bytes are all sent as they are written is never closed by the bound, however long it lasts
/// with nothing written after.
@Test(.timeLimit(.minutes(1))) func aConnectionWithNothingWaitingIsNotClosed() throws {
  let connection = try Connection()
  for _ in 0..<10 {
    connection.answer()
    connection.socket.take()
    connection.advance(by: WriteStallBound.lookInterval)
  }
  connection.advance(by: .hours(1))
  #expect(connection.socket.closes.isEmpty)
}

// MARK: - A listener's connections

/// The largest answer a caller without a key can draw from the coordinator: an enrollment response.
private let largeAnswer = 4 << 20

/// A listener serving `GET /large`, `largeAnswer` bytes, built as the listeners are, its sockets as theirs, with the
/// bound given and an idle bound of a minute; run for `body` with its port.
private func servingLarge(
  _ closings: Closings, _ body: (_ port: Int) async throws -> Void
) async throws {
  let router = Router()
  router.get("/large") { _, _ in ByteBuffer(repeating: 0x61, count: largeAnswer) }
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

#if os(macOS)
  /// The bytes of the body of the one answer `received` holds, past its head; nil before its head has all arrived.
  private func bodyCount(of received: [UInt8]) -> Int? {
    let separator = Array("\r\n\r\n".utf8)
    guard let end = received.indices.first(where: { received[$0...].starts(with: separator) }) else {
      return nil
    }
    return received.count - end - separator.count
  }

  /// Reads `connection` at 64 KB each 250 ms until it holds the whole large answer or the listener ends it. It runs
  /// on a thread of its own, sleeping and reading with blocking calls: a starved cooperative pool would pause a task
  /// past the listener's bound, and the client would no longer be a steady one.
  private func readSteadily(
    _ connection: RawConnection, since started: ContinuousClock.Instant
  ) async throws -> (bytes: [UInt8], ending: RawConnection.Received.Ending) {
    try await withCheckedThrowingContinuation { continuation in
      Thread.detachNewThread {
        continuation.resume(
          with: Result {
            var received: [UInt8] = []
            var ending = RawConnection.Received.Ending.open
            while bodyCount(of: received).map({ $0 < largeAnswer }) ?? true, ending == .open {
              guard ContinuousClock.now - started < testWaitLimit else { throw StillOpen() }
              Thread.sleep(forTimeInterval: 0.25)
              let read = connection.read(atMost: 64 << 10)
              received += read.bytes
              ending = read.ending
            }
            return (received, ending)
          })
      }
    }
  }

  /// A client reading a large answer steadily, at 256 KB a second, gets all of it over several bounds. The listener sees
  /// only the client's kernel taking bytes, in steps its buffering sets, so this rate keeps above what a 2 s bound needs
  /// on macOS. It guards against a bound that cuts off readers it should not; it passes with the bound counting progress
  /// only once the socket reports room, so it does not tell that apart from a finer measure.
  ///
  /// macOS only, where the listeners run: on Linux, where only the library builds, the step is the server's own send
  /// buffer, which the kernel grows as it sends, and a reader at this rate is closed partway.
  @Test(.timeLimit(.minutes(1))) func aSteadyReaderOfALargeAnswerGetsItWhole() async throws {
    let closings = Closings(seconds: 2)
    try await servingLarge(closings) { port in
      let connection = try RawConnection(port: port, receiveBufferBytes: 32 << 10)
      #expect(try await connection.write("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
      let started = ContinuousClock.now
      let received = try await readSteadily(connection, since: started)
      #expect(received.ending == .open)
      #expect(bodyCount(of: received.bytes) == largeAnswer)
      #expect(
        ContinuousClock.now - started > .seconds(2 * closings.stalls.seconds), "read faster than the bound")
    }
    #expect(closings.closed == nil)
  }
#endif

/// A client that stops reading partway through a large answer, with no other request sent, is closed by the bound,
/// long before the idle bound, and the closing is counted. There is no lower bound on when: the last progress the
/// listener sees can come before the client stops, as the client goes on reading what its own buffer holds.
/// `bytesWaitingWithNoneSentCloseTheirConnectionAtTheBound` pins the bound itself, on virtual time.
@Test(.timeLimit(.minutes(1))) func aReaderThatStopsPartwayIsClosedAtTheBound() async throws {
  let closings = Closings(seconds: 1)
  try await servingLarge(closings) { port in
    let connection = try RawConnection(port: port, receiveBufferBytes: 32 << 10)
    #expect(try await connection.write("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    let partway = try await connection.receive(within: testWaitLimit) { $0.count >= 100 << 10 }
    #expect(partway.ending == .open)
    try await eventually(timeout: .seconds(10)) {
      closings.metrics.value(MetricCatalog.listenerConnections, ["listener": "scrape"]) == 0
    }
  }
  #expect(closings.closed == 1)
}

/// The scrape listener has the bound too, as its setting gives it: a scraper that sends scrapes back to back and reads
/// none of the answers is closed once they stall. The closing is counted and logged.
@Test(.timeLimit(.minutes(1))) func aScraperThatPipelinesAndReadsNothingIsClosedOnceItsAnswersStall()
  async throws
{
  let scene = try Scene()
  var settings = ScrapeSettings()
  settings.writeStallSeconds = 2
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
      ["listener": "scrape", "write_stall_seconds": "2", "suppressed": "0"]
    ])
  running.cancel()
  try await value(of: running)
}
