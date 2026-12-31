import CerebryteProtocol
import CerebryteTestSupport
import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOWebSocket
import Synchronization
import Testing

// A coordinator's side of the gateway link of the tests' own, on a loopback port: it reads the upgrade request as
// bytes, answers it as told, then reads and writes WebSocket frames, so a test sees what the dialer sends on the wire.

/// A listener on a loopback port the system picks, answering each upgrade as ``answer`` says, and handing each
/// connection it upgrades to the test in turn.
final class FakeListener: Sendable {
  /// How the listener answers an upgrade request.
  enum Answer: Sendable {
    /// `101`, naming `subprotocol`, or none.
    case upgrade(subprotocol: String?)
    /// `status`, and the connection closed.
    case status(Int)
  }

  let port: Int
  private let channel: any Channel
  private let state: Shared
  private let upgraded: AsyncStream<FakeLinkConnection>.Continuation
  private let stream: AsyncStream<FakeLinkConnection>

  /// The upgrade requests read, in order, each as its head's text.
  var requests: [String] { state.value.withLock { $0.requests } }

  var answer: Answer {
    get { state.value.withLock { $0.answer } }
    set { state.value.withLock { $0.answer = newValue } }
  }

  /// Run as each upgrade request is read, before it is answered.
  var beforeAnswer: (@Sendable () -> Void)? {
    get { state.value.withLock { $0.beforeAnswer } }
    set { state.value.withLock { $0.beforeAnswer = newValue } }
  }

  /// - Parameter receiveBuffer: the bytes each connection's socket buffers for reading, when not the system's: few,
  ///   so a dialer whose connection is not read soon cannot write.
  init(answer: Answer = .upgrade(subprotocol: Link.subprotocol), receiveBuffer: Int32? = nil) async throws {
    let state = Shared(answer)
    let (stream, upgraded) = AsyncStream<FakeLinkConnection>.makeStream()
    self.state = state
    self.stream = stream
    self.upgraded = upgraded
    let accepted = { @Sendable (connection: FakeLinkConnection) in
      state.value.withLock { $0.connections.append(connection) }
      upgraded.yield(connection)
    }
    var bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
    if let receiveBuffer {
      // Set on the listening socket, so each connection takes it before its window is first told.
      bootstrap = bootstrap.serverChannelOption(.socketOption(.so_rcvbuf), value: receiveBuffer)
    }
    channel =
      try await bootstrap
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.addHandler(
            FakeHandshake(
              answer: { state.value.withLock { $0.answer } },
              read: { request in
                let before = state.value.withLock { state in
                  state.requests.append(request)
                  return state.beforeAnswer
                }
                before?()
              }, upgraded: accepted))
        }
      }
      .bind(host: "127.0.0.1", port: 0).get()
    port = try #require(channel.localAddress?.port)
  }

  /// The next connection upgraded, waited for no longer than ``testWaitLimit``.
  func next() async throws -> FakeLinkConnection {
    let stream = stream
    return try await value(
      of: Task {
        var iterator = stream.makeAsyncIterator()
        guard let next = await iterator.next() else { throw Undialed() }
        return next
      })
  }

  /// Every connection upgraded so far.
  var connections: [FakeLinkConnection] { state.value.withLock { $0.connections } }

  /// Stops listening and closes every connection.
  func close() async throws {
    for connection in connections { try? await connection.channel.close() }
    try await channel.close()
    upgraded.finish()
  }
}

extension FakeListener {
  /// What the listener's connections share: its answer, the requests read, the connections upgraded, and what runs
  /// before each answer.
  fileprivate final class Shared: Sendable {
    let value:
      Mutex<
        (
          answer: Answer, requests: [String], connections: [FakeLinkConnection],
          beforeAnswer: (@Sendable () -> Void)?
        )
      >
    init(_ answer: Answer) { value = Mutex((answer, [], [], nil)) }
  }
}

/// One connection the listener upgraded: the frames the dialer sent, and the listener's writes.
final class FakeLinkConnection: Sendable {
  let channel: any Channel
  private let frames: AsyncStream<WebSocketFrame>

  fileprivate init(channel: any Channel, frames: AsyncStream<WebSocketFrame>) {
    self.channel = channel
    self.frames = frames
  }

  /// The next frame the dialer sent, nil once the connection closed, waited for no longer than ``testWaitLimit``.
  func nextFrame() async throws -> WebSocketFrame? {
    let frames = frames
    return try await value(
      of: Task {
        var iterator = frames.makeAsyncIterator()
        return await iterator.next()
      })
  }

  /// The next link message the dialer sent, nil once it closed the link or the connection.
  func next() async throws -> LinkMessage? {
    guard let frame = try await nextFrame(), frame.opcode == .binary else { return nil }
    #expect(frame.maskKey != nil)
    return try LinkMessage(decoding: Data(frame.unmaskedData.readableBytesView), sentBy: .dialer)
  }

  /// The code of the close the dialer sent next, skipping its messages before it; nil for one with no code or none.
  func closeCode() async throws -> UInt16? {
    while let frame = try await nextFrame() {
      guard frame.opcode == .connectionClose else { continue }
      var data = frame.unmaskedData
      return data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    }
    return nil
  }

  /// Sends `message`, unmasked, as a server sends it.
  func send(_ message: LinkMessage) async throws {
    try await channel.writeAndFlush(
      WebSocketFrame(fin: true, opcode: .binary, data: ByteBuffer(bytes: try message.encoded())))
  }

  /// Reads the sign-in, and answers it with `reply`, 200 by default.
  @discardableResult
  func answerSignIn(_ reply: LinkReply = LinkReply(status: 200, body: Data())) async throws -> Data {
    guard case .signIn(let signIn) = try await next() else { throw Undialed() }
    try await send(.signInAnswer(reply))
    return signIn
  }

  /// Closes the link with `code`, and `text` as its reason.
  func close(_ code: UInt16, _ text: String = "") async throws {
    try await close(payload: closePayload(code, text))
  }

  /// Closes the link with a close carrying `payload`.
  func close(payload: [UInt8]) async throws {
    try await channel.writeAndFlush(
      WebSocketFrame(fin: true, opcode: .connectionClose, data: ByteBuffer(bytes: payload)))
  }
}

/// What the listener did not see: a connection, or the sign-in first on one.
struct Undialed: Error {}

/// Reads an upgrade request's head, answers it, and on a `101` turns the connection to WebSocket frames.
private final class FakeHandshake: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = ByteBuffer
  typealias OutboundOut = ByteBuffer

  private let answer: @Sendable () -> FakeListener.Answer
  private let read: @Sendable (String) -> Void
  private let upgraded: @Sendable (FakeLinkConnection) -> Void
  private var buffer = ByteBuffer()

  init(
    answer: @escaping @Sendable () -> FakeListener.Answer, read: @escaping @Sendable (String) -> Void,
    upgraded: @escaping @Sendable (FakeLinkConnection) -> Void
  ) {
    self.answer = answer
    self.read = read
    self.upgraded = upgraded
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    var bytes = unwrapInboundIn(data)
    buffer.writeBuffer(&bytes)
    let text = String(decoding: buffer.readableBytesView, as: UTF8.self)
    guard let end = text.range(of: "\r\n\r\n") else { return }
    let head = String(text[..<end.lowerBound])
    buffer.moveReaderIndex(forwardBy: text.utf8.distance(from: text.startIndex, to: end.upperBound))
    read(head)
    switch answer() {
    case .status(let status):
      let response = "HTTP/1.1 \(status) Refused\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
      let channel = context.channel
      context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: response))).whenComplete { _ in
        channel.close(promise: nil)
      }
    case .upgrade(let subprotocol):
      let key = Self.header("sec-websocket-key", in: head) ?? ""
      let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
        .base64EncodedString()
      var response = "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: upgrade\r\n"
      response += "sec-websocket-accept: \(accept)\r\n"
      if let subprotocol { response += "sec-websocket-protocol: \(subprotocol)\r\n" }
      context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: response + "\r\n")), promise: nil)
      let (frames, continuation) = AsyncStream<WebSocketFrame>.makeStream()
      let channel = context.channel
      do {
        try context.pipeline.syncOperations.addHandlers(
          [
            WebSocketFrameEncoder(), ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: 1 << 23)),
            FrameSink(continuation),
          ], position: .after(self))
      } catch {
        context.close(promise: nil)
        return
      }
      upgraded(FakeLinkConnection(channel: channel, frames: frames))
      let rest = buffer
      buffer = ByteBuffer()
      if rest.readableBytes > 0 { context.fireChannelRead(NIOAny(rest)) }
      context.pipeline.syncOperations.removeHandler(self, promise: nil)
    }
  }

  /// The value of header `name` in request head `head`.
  static func header(_ name: String, in head: String) -> String? {
    for line in head.components(separatedBy: "\r\n").dropFirst() {
      guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name else { continue }
      return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    return nil
  }
}

/// Hands each frame read on to the test, and finishes once the connection closes.
private final class FrameSink: ChannelInboundHandler {
  typealias InboundIn = WebSocketFrame

  private let continuation: AsyncStream<WebSocketFrame>.Continuation

  init(_ continuation: AsyncStream<WebSocketFrame>.Continuation) { self.continuation = continuation }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) { continuation.yield(unwrapInboundIn(data)) }

  func channelInactive(context: ChannelHandlerContext) {
    continuation.finish()
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    continuation.finish()
    context.close(promise: nil)
  }
}
