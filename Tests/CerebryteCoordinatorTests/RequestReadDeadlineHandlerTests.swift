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

// The read deadline's handler on its own, on an event loop whose time moves only when a test moves it: when the
// deadline fires, to the nanosecond, however loaded the machine (docs/operations.md, "Connection limits").

/// Takes the connection's closes in place of the socket: a close of its write side is recorded and goes no further,
/// so the connection stays open as a socket's does once only its write side is shut. A whole close is recorded and
/// closes it.
private final class Closes: ChannelOutboundHandler {
  typealias OutboundIn = Any

  var modes: [CloseMode] = []

  func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
    modes.append(mode)
    guard mode == .all else {
      promise?.succeed(())
      return
    }
    context.close(mode: mode, promise: promise)
  }
}

/// The handler with a 10 s deadline, behind ``Closes``, and the registry it counts in.
private struct Connection {
  static let seconds: Int64 = 10

  let channel: EmbeddedChannel
  let closes = Closes()
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)

  init() throws {
    let closings = RequestReadDeadline.Closings(
      listener: .api, seconds: Self.seconds, metrics: metrics, clock: SystemWallClock(),
      logger: Logger(label: "test") { _ in CapturedLog() })
    channel = EmbeddedChannel()
    try channel.pipeline.syncOperations.addHandlers([closes, RequestReadDeadline(closings: closings)])
  }

  var closedAtDeadline: Double? {
    metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, ["listener": "api"])
  }

  func advance(by amount: TimeAmount) { channel.embeddedEventLoop.advanceTime(by: amount) }

  func receive(_ part: HTTPRequestPart) throws { try channel.writeInbound(part) }

  /// Writes `part` of an answer, as the server's handler does.
  func answer(_ part: HTTPResponsePart) { channel.write(part, promise: nil) }

  /// What the handler wrote, in order.
  func written() throws -> [HTTPResponsePart] {
    var parts: [HTTPResponsePart] = []
    while let part = try channel.readOutbound(as: HTTPResponsePart.self) { parts.append(part) }
    return parts
  }

  /// What the handler passed on to the server's handler, in order.
  func passedOn() throws -> [HTTPRequestPart] {
    var parts: [HTTPRequestPart] = []
    while let part = try channel.readInbound(as: HTTPRequestPart.self) { parts.append(part) }
    return parts
  }
}

private let head = HTTPRequestPart.head(
  HTTPRequest(method: .post, scheme: nil, authority: "localhost", path: "/jobs"))
private let timedOut: [HTTPResponsePart] = [
  .head(HTTPResponse(status: .requestTimeout, headerFields: [.connection: "close", .contentLength: "0"])),
  .end(nil),
]

/// A request whose end has not come at the deadline is answered 408 with `Connection: close`, at the deadline and
/// not a nanosecond before, and its connection's write side is shut. It is counted.
@Test(.timeLimit(.minutes(1)))
func aRequestNotArrivedAtTheDeadlineIsAnswered408ThenItsWriteSideShut() throws {
  let connection = try Connection()
  try connection.receive(head)
  try connection.receive(.body(ByteBuffer(string: "par")))
  connection.advance(by: .seconds(Connection.seconds) - .nanoseconds(1))
  #expect(try connection.written().isEmpty)
  #expect(connection.closes.modes.isEmpty)

  connection.advance(by: .nanoseconds(1))
  #expect(try connection.written() == timedOut)
  #expect(connection.closes.modes == [.output])
  #expect(connection.closedAtDeadline == 1)
}

/// Bytes between requests that make no part are a head still arriving: its deadline runs from them.
@Test(.timeLimit(.minutes(1))) func aHeadStillArrivingHasTheDeadline() throws {
  let connection = try Connection()
  connection.channel.pipeline.fireChannelReadComplete()
  connection.advance(by: .seconds(Connection.seconds))
  #expect(try connection.written() == timedOut)
  #expect(connection.closes.modes == [.output])
}

/// Once its write side is shut, what the client still sends is thrown away, an answer the server still writes is
/// refused, and the connection closes when the client closes its own side. The client's close is raised here by the
/// test, on a connection that ``Closes`` keeps open past the shut: on a real one, NIO raises it only when the client
/// closes while the last answer is still being written. Once the write side is shut, the client's close closes the
/// connection whole, without it.
@Test(.timeLimit(.minutes(1))) func afterThe408InputIsThrownAwayUntilTheClientCloses() throws {
  let connection = try Connection()
  try connection.receive(head)
  connection.advance(by: .seconds(Connection.seconds))
  #expect(try connection.passedOn() == [head])
  #expect(try connection.written() == timedOut)
  try connection.receive(.body(ByteBuffer(string: "more")))
  try connection.receive(.end(nil))
  #expect(try connection.passedOn().isEmpty)
  var refused: (any Error)?
  connection.channel.writeAndFlush(HTTPResponsePart.head(HTTPResponse(status: .ok))).assumeIsolated()
    .whenFailure { refused = $0 }
  #expect(refused as? ChannelError == .outputClosed)
  #expect(try connection.written().isEmpty)
  #expect(connection.closes.modes == [.output])

  connection.channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
  #expect(connection.closes.modes == [.output, .all])
}

/// A client that keeps sending after the 408 is closed on one more deadline. That closing is not counted again.
@Test(.timeLimit(.minutes(1))) func aClientThatKeepsSendingAfterThe408IsClosedOneDeadlineLater() throws {
  let connection = try Connection()
  try connection.receive(head)
  connection.advance(by: .seconds(Connection.seconds))
  try connection.receive(.body(ByteBuffer(string: "more")))
  connection.advance(by: .seconds(Connection.seconds) - .nanoseconds(1))
  #expect(connection.closes.modes == [.output])
  connection.advance(by: .nanoseconds(1))
  #expect(connection.closes.modes == [.output, .all])
  #expect(connection.closedAtDeadline == 1)
}

/// An answer to a request still arriving says `Connection: close`. Once it is written the write side is shut, what
/// the client still sends is thrown away, and the connection is closed at the request's deadline. Nothing is
/// counted: the request was answered.
@Test(.timeLimit(.minutes(1)))
func anAnswerBeforeItsRequestHasArrivedShutsTheWriteSideUntilTheDeadline() throws {
  let connection = try Connection()
  try connection.receive(head)
  connection.advance(by: .seconds(4))
  connection.answer(.head(HTTPResponse(status: .contentTooLarge)))
  connection.answer(.end(nil))
  connection.channel.flush()
  #expect(
    try connection.written() == [
      .head(HTTPResponse(status: .contentTooLarge, headerFields: [.connection: "close"])), .end(nil),
    ])
  #expect(connection.closes.modes == [.output])
  try connection.receive(.body(ByteBuffer(string: "more")))
  #expect(try connection.passedOn() == [head])

  connection.advance(by: .seconds(Connection.seconds - 4) - .nanoseconds(1))
  #expect(connection.closes.modes == [.output])
  connection.advance(by: .nanoseconds(1))
  #expect(connection.closes.modes == [.output, .all])
  #expect(try connection.written().isEmpty)
  #expect(connection.closedAtDeadline == nil)
}

/// A request that has all arrived waits for its answer as long as it takes: the deadline is over.
@Test(.timeLimit(.minutes(1))) func aRequestThatHasArrivedWaitsForItsAnswerPastTheDeadline() throws {
  let connection = try Connection()
  try connection.receive(head)
  try connection.receive(.end(nil))
  connection.advance(by: .seconds(60))
  #expect(try connection.written().isEmpty)
  #expect(connection.closes.modes.isEmpty)
  connection.answer(.head(HTTPResponse(status: .noContent)))
  connection.answer(.end(nil))
  connection.channel.flush()
  #expect(try connection.written() == [.head(HTTPResponse(status: .noContent)), .end(nil)])
  #expect(connection.closes.modes.isEmpty)
}

/// A request begun while the last one waits for its answer, or while that answer is still being written, has a
/// deadline of its own, but no 408: it would be read as the answer to the one before, or inside it. The connection is
/// closed instead.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aRequestPastItsDeadlineBehindAnAnswerOwedClosesWithout408(answerBegun: Bool) throws {
  let connection = try Connection()
  try connection.receive(head)
  try connection.receive(.end(nil))
  if answerBegun {
    connection.answer(.head(HTTPResponse(status: .ok)))
    connection.channel.flush()
    #expect(try connection.written() == [.head(HTTPResponse(status: .ok))])
  }
  try connection.receive(head)
  connection.advance(by: .seconds(Connection.seconds))
  #expect(try connection.written().isEmpty)
  #expect(connection.closes.modes == [.all])
  #expect(connection.closedAtDeadline == 1)
}
