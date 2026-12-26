import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import HTTPTypes
import HummingbirdCore
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteScrape

// The idle bound's handler on its own, on an event loop whose time moves only when a test moves it: when it closes a
// connection, to the nanosecond, however loaded the machine (docs/operations.md, "Connection limits").

/// The handler with a 10 s bound, counting in a registry of its own and logging to a log of its own.
private struct Connection {
  static let seconds: Int64 = 10

  let channel = EmbeddedChannel()
  let closings: ConnectionIdleBound.Closings
  let metrics: MetricRegistry
  let log: CapturedLog
  let clock: ManualClock

  init(closings: ConnectionIdleBound.Closings, metrics: MetricRegistry, log: CapturedLog, clock: ManualClock)
    throws
  {
    self.closings = closings
    self.metrics = metrics
    self.log = log
    self.clock = clock
    try channel.pipeline.syncOperations.addHandler(ConnectionIdleBound(closings: closings))
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
  }

  init() throws {
    let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
    let log = CapturedLog()
    let clock = ManualClock(1_700_000_000)
    let closings = ConnectionIdleBound.Closings(
      listener: .api, seconds: Self.seconds, metrics: metrics, clock: clock,
      logger: Logger(label: "test") { _ in log })
    try self.init(closings: closings, metrics: metrics, log: log, clock: clock)
  }

  /// Another connection on the same listener, counting and logging where this one does.
  func another() throws -> Connection {
    try Connection(closings: closings, metrics: metrics, log: log, clock: clock)
  }

  var closedIdle: Double? { metrics.value(MetricCatalog.listenerIdleClosedTotal, ["listener": "api"]) }

  var lines: [(Logger.Level, Logger.Metadata)] {
    log.all.filter { $0.1 == "listener_idle" }.map { ($0.0, $0.2) }
  }

  var isOpen: Bool { channel.isActive }

  func advance(by amount: TimeAmount) { channel.embeddedEventLoop.advanceTime(by: amount) }

  func receive(_ part: HTTPRequestPart) throws { try channel.writeInbound(part) }

  /// Writes `part` of an answer, as the server's handler does, without the socket taking it.
  func answer(_ part: HTTPResponsePart) { channel.write(part, promise: nil) }

  /// Advances to a nanosecond before the bound, checks the connection is open, then to the bound, and checks it is
  /// closed.
  func expectClosedAfterTheBound(sourceLocation: SourceLocation = #_sourceLocation) {
    advance(by: .seconds(Self.seconds) - .nanoseconds(1))
    #expect(isOpen, sourceLocation: sourceLocation)
    advance(by: .nanoseconds(1))
    #expect(!isOpen, sourceLocation: sourceLocation)
  }
}

private let head = HTTPRequestPart.head(
  HTTPRequest(method: .post, scheme: nil, authority: "localhost", path: "/jobs"))
private let answerHead = HTTPResponsePart.head(HTTPResponse(status: .ok))

/// A connection on which nothing arrives is closed at the bound from when it opens, and not a nanosecond before.
/// Each closing is counted; one is logged per window, with those not logged since the last.
@Test(.timeLimit(.minutes(1))) func aSilentConnectionIsClosedAtTheIdleBound() throws {
  let first = try Connection()
  first.expectClosedAfterTheBound()
  #expect(first.closedIdle == 1)
  #expect(first.lines.map(\.0) == [.info])
  #expect(
    first.lines.map(\.1) == [["listener": "api", "connection_idle_seconds": "10", "suppressed": "0"]])

  let second = try first.another()
  second.expectClosedAfterTheBound()
  #expect(first.closedIdle == 2)
  #expect(first.lines.count == 1)

  first.clock.advance(by: Double(ConnectionIdleBound.logWindowSeconds))
  let third = try first.another()
  third.expectClosedAfterTheBound()
  #expect(first.closedIdle == 3)
  #expect(
    first.lines.last?.1 == ["listener": "api", "connection_idle_seconds": "10", "suppressed": "1"])
}

/// Every part of a request read restarts the bound while it arrives.
@Test(.timeLimit(.minutes(1))) func eachPartOfARequestRestartsTheBound() throws {
  let connection = try Connection()
  connection.advance(by: .seconds(Connection.seconds - 1))
  try connection.receive(head)
  connection.advance(by: .seconds(Connection.seconds - 1))
  try connection.receive(.body(ByteBuffer(string: "a")))
  connection.expectClosedAfterTheBound()
}

/// A request that has all arrived and waits for its answer, as a claim does, is never idle, however long it waits.
/// Once its answer is written the bound runs again, from then: on its own, the handler hears of no wait for the
/// answer's bytes to be sent (``aSlowlyReadAnswerIsNotIdleWhileItsBytesWait``).
@Test(.timeLimit(.minutes(1))) func aRequestWaitingForItsAnswerIsNotIdle() throws {
  let connection = try Connection()
  try connection.receive(head)
  try connection.receive(.end(nil))
  connection.advance(by: .seconds(10 * Connection.seconds))
  #expect(connection.isOpen)
  connection.answer(answerHead)
  connection.advance(by: .seconds(Connection.seconds))
  #expect(connection.isOpen)
  connection.answer(.end(nil))
  connection.expectClosedAfterTheBound()
  #expect(connection.closedIdle == 1)
}

/// Two requests in flight: the first's answer does not start the bound while the second still waits for its own.
@Test(.timeLimit(.minutes(1))) func theBoundWaitsForTheLastAnswer() throws {
  let connection = try Connection()
  for _ in 1...2 {
    try connection.receive(head)
    try connection.receive(.end(nil))
  }
  connection.answer(answerHead)
  connection.answer(.end(nil))
  connection.advance(by: .seconds(2 * Connection.seconds))
  #expect(connection.isOpen)
  connection.answer(answerHead)
  connection.answer(.end(nil))
  connection.expectClosedAfterTheBound()
}

/// A connection the client closes is not counted, and its bound does not run on after it.
@Test(.timeLimit(.minutes(1))) func aConnectionClosedOtherwiseIsNotCounted() throws {
  let connection = try Connection()
  try connection.channel.close().wait()
  connection.advance(by: .seconds(2 * Connection.seconds))
  #expect(connection.closedIdle == nil)
  #expect(connection.lines.isEmpty)
}

/// An answer that ends while the next request is still arriving does not restart the bound: that request's own
/// parts do.
@Test(.timeLimit(.minutes(1))) func anAnswerEndingWhileARequestArrivesDoesNotRestartTheBound() throws {
  let connection = try Connection()
  try connection.receive(head)
  try connection.receive(.end(nil))
  try connection.receive(head)
  connection.advance(by: .seconds(Connection.seconds / 2))
  connection.answer(answerHead)
  connection.answer(.end(nil))
  connection.advance(by: .seconds(Connection.seconds / 2) - .nanoseconds(1))
  #expect(connection.isOpen)
  connection.advance(by: .nanoseconds(1))
  #expect(!connection.isOpen)
}

// With the read deadline's handler before it, as the API listener has them.

/// Takes the connection's closes in place of the socket: a close of its write side goes no further, so the
/// connection stays open as a socket's does once only its write side is shut.
private final class HalfCloses: ChannelOutboundHandler {
  typealias OutboundIn = Any

  func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
    guard mode == .all else {
      promise?.succeed(())
      return
    }
    context.close(mode: mode, promise: promise)
  }
}

/// A connection through the read deadline's handler, with a 10 s deadline, then the idle bound, with `idleSeconds`,
/// counting in one registry.
private struct DeadlineThenIdle {
  static let readSeconds: Int64 = 10

  let channel = EmbeddedChannel()
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)

  init(idleSeconds: Int64) throws {
    let clock = ManualClock(1_700_000_000)
    let logger = Logger(label: "test") { _ in CapturedLog() }
    let read = RequestReadDeadline.Closings(
      listener: .api, seconds: Self.readSeconds, metrics: metrics, clock: clock, logger: logger)
    let idle = ConnectionIdleBound.Closings(
      listener: .api, seconds: idleSeconds, metrics: metrics, clock: clock, logger: logger)
    try channel.pipeline.syncOperations.addHandlers([
      HalfCloses(), RequestReadDeadline(closings: read), ConnectionIdleBound(closings: idle),
    ])
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
  }

  var closedAtDeadline: Double? {
    metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, ["listener": "api"])
  }
  var closedIdle: Double? { metrics.value(MetricCatalog.listenerIdleClosedTotal, ["listener": "api"]) }

  func advance(by amount: TimeAmount) { channel.embeddedEventLoop.advanceTime(by: amount) }
}

/// A connection the read deadline is closing after its 408 is left to it: the idle bound, due while it lingers, does
/// not close it, and it is counted once, at the deadline, when it closes one deadline after the 408.
@Test(.timeLimit(.minutes(1))) func aConnectionLingeringAfterA408IsNotClosedIdle() throws {
  let connection = try DeadlineThenIdle(idleSeconds: 30)
  connection.advance(by: .seconds(15))
  // Bytes of a head that has not all arrived: a read that gives no part.
  connection.channel.pipeline.fireChannelReadComplete()
  connection.advance(by: .seconds(DeadlineThenIdle.readSeconds))
  #expect(connection.closedAtDeadline == 1)
  connection.advance(by: .seconds(DeadlineThenIdle.readSeconds) - .nanoseconds(1))
  #expect(connection.channel.isActive)
  connection.advance(by: .nanoseconds(1))
  #expect(!connection.channel.isActive)
  #expect(connection.closedAtDeadline == 1)
  #expect(connection.closedIdle == nil)
}

/// A connection the read deadline is closing after an answer sent before its request arrived whole is left to it too,
/// with a bound shorter than the deadline: it closes at the request's deadline, not idle.
@Test(.timeLimit(.minutes(1))) func aConnectionLingeringAfterAnEarlyAnswerIsNotClosedIdle() throws {
  let connection = try DeadlineThenIdle(idleSeconds: 2)
  try connection.channel.writeInbound(head)
  connection.channel.write(HTTPResponsePart.head(HTTPResponse(status: .notFound)), promise: nil)
  connection.channel.write(HTTPResponsePart.end(nil), promise: nil)
  connection.advance(by: .seconds(DeadlineThenIdle.readSeconds) - .nanoseconds(1))
  #expect(connection.channel.isActive)
  connection.advance(by: .nanoseconds(1))
  #expect(!connection.channel.isActive)
  #expect(connection.closedIdle == nil)
}

/// An answer the server's handler still writes once the read deadline is closing the connection does not start the
/// bound again: the connection closes one deadline after the 408, not idle. The request is trickled a part a second,
/// so the bound does not close it before its deadline.
@Test(.timeLimit(.minutes(1))) func anAnswerWrittenWhileLingeringDoesNotStartTheBound() throws {
  let connection = try DeadlineThenIdle(idleSeconds: 2)
  try connection.channel.writeInbound(head)
  for _ in 1...DeadlineThenIdle.readSeconds {
    connection.advance(by: .seconds(1))
    try connection.channel.writeInbound(HTTPRequestPart.body(ByteBuffer(string: "a")))
  }
  #expect(connection.closedAtDeadline == 1)
  #expect(connection.closedIdle == nil)
  connection.channel.write(HTTPResponsePart.head(HTTPResponse(status: .ok)), promise: nil)
  connection.channel.write(HTTPResponsePart.end(nil), promise: nil)
  connection.advance(by: .seconds(DeadlineThenIdle.readSeconds) - .nanoseconds(1))
  #expect(connection.channel.isActive)
  connection.advance(by: .nanoseconds(1))
  #expect(!connection.channel.isActive)
  #expect(connection.closedIdle == nil)
}

// With the write bounds and the HTTP handlers before it, as the API listener has them.

/// Stands in for the socket of a client reading slowly: what is flushed to it waits in the channel, unsent, until the
/// test lets it take it.
private final class SlowSocket: ChannelOutboundHandler {
  typealias OutboundIn = Any

  private var context: ChannelHandlerContext?

  func handlerAdded(context: ChannelHandlerContext) { self.context = context }

  func flush(context: ChannelHandlerContext) {}

  /// Sends every byte waiting.
  func take() { context?.flush() }
}

/// A connection set up as the API listener sets one up, behind ``SlowSocket``: the write bounds, the server's HTTP
/// handlers, the read deadline's and the idle bound's, with a 10 s bound. The write bounds hold a byte a second
/// after an allowance of a minute, so they close nothing here. It must be closed before it is let go: the server's
/// writer to it, held in `served`, is finished only as it closes.
private struct ServedConnection {
  static let idleSeconds: Int64 = 10

  let channel = EmbeddedChannel()
  let socket = SlowSocket()
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
  let served: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>

  init() throws {
    let clock = ManualClock(1_700_000_000)
    let logger = Logger(label: "test") { _ in CapturedLog() }
    let read = RequestReadDeadline.Closings(
      listener: .api, seconds: 10, metrics: metrics, clock: clock, logger: logger)
    let idle = ConnectionIdleBound.Closings(
      listener: .api, seconds: Self.idleSeconds, metrics: metrics, clock: clock, logger: logger)
    let stalls = WriteStalls(
      listener: .api, allowanceSeconds: 60, minimumBytesPerSecond: 1, maximumWaitSeconds: 3_600,
      metrics: metrics, clock: clock, logger: logger)
    try channel.pipeline.syncOperations.addHandler(socket)
    let http = HTTP1Channel(
      responder: { _, _, _ in },
      configuration: .init(
        additionalChannelHandlers: [RequestReadDeadline(closings: read), ConnectionIdleBound(closings: idle)])
    )
    served = try ClosingStalledConnections(base: http, stalls: stalls).setup(channel: channel, logger: logger)
      .wait()
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
  }

  var closedIdle: Double? { metrics.value(MetricCatalog.listenerIdleClosedTotal, ["listener": "api"]) }

  func advance(by amount: TimeAmount) { channel.embeddedEventLoop.advanceTime(by: amount) }

  /// A request read whole, then its answer of `count` bytes written and flushed, as the server's handler does.
  func answerARequest(with count: Int) throws {
    try channel.writeInbound(ByteBuffer(string: "GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    channel.write(
      HTTPResponsePart.head(HTTPResponse(status: .ok, headerFields: [.contentLength: "\(count)"])),
      promise: nil)
    channel.write(HTTPResponsePart.body(ByteBuffer(repeating: 0x61, count: count)), promise: nil)
    channel.writeAndFlush(HTTPResponsePart.end(nil), promise: nil)
  }
}

/// A single answer read slowly is not idle while its bytes wait to be sent, however long past the bound: the write
/// bounds' wait reaches the idle bound through the server's HTTP handlers, and it stands down. Once a look finds the
/// answer all sent, the bound runs again from that look, and closes the connection idle the bound after it.
@Test(.timeLimit(.minutes(1))) func aSlowlyReadAnswerIsNotIdleWhileItsBytesWait() throws {
  let connection = try ServedConnection()
  defer { _ = try? connection.channel.close().wait() }
  try connection.answerARequest(with: 4 << 20)
  connection.advance(by: .seconds(6 * ServedConnection.idleSeconds) + .milliseconds(500))
  #expect(connection.channel.isActive)
  connection.socket.take()
  // The wait began as the answer was flushed, at 0, so the look that finds it all sent is at 61 s.
  connection.advance(by: .milliseconds(500))
  connection.advance(by: .seconds(ServedConnection.idleSeconds) - .nanoseconds(1))
  #expect(connection.channel.isActive)
  connection.advance(by: .nanoseconds(1))
  #expect(!connection.channel.isActive)
  #expect(connection.closedIdle == 1)
}
