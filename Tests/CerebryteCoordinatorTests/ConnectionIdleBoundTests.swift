import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import HTTPTypes
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Testing

@testable import CerebryteCoordinator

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
/// Once its answer is written the bound runs again, from then: whether or not the socket has taken the answer.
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
