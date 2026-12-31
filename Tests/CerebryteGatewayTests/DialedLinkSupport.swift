import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Synchronization
import Testing

@testable import CerebryteGateway

// A dialed link's handler on a testing channel, whose time moves only when a test moves it, and the coordinator's
// side of it: the frames it reads and sends.

/// Holds back every write's promise until released, as a socket that sends nothing does; the writes go on.
final class HeldWrites: ChannelOutboundHandler, @unchecked Sendable {
  typealias OutboundIn = Any

  private var held: [EventLoopPromise<Void>] = []
  var holding = false

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    guard holding, let promise else { return context.write(data, promise: promise) }
    held.append(promise)
    context.write(data, promise: nil)
  }

  func release() {
    let released = held
    held = []
    for promise in released { promise.succeed(()) }
  }
}

/// One dialed link on a testing channel, over a composed gateway's exchanges, its sign-in sent unless `started` is
/// false; `signedIns` counts the passes it was told of.
struct TestDialedLink {
  static let signIn = Data("sign-in".utf8)

  let link: LinkScene
  let channel: NIOAsyncTestingChannel
  let handle: DialedLinkHandle
  let held: HeldWrites
  private let passes = Tally()

  init(
    settings: GatewaySettings = GatewaySettings(), timings: DialedLinkTimings = DialedLinkTimings(),
    started: Bool = true
  ) async throws {
    link = try LinkScene(try GatewayScene(), settings: settings)
    let passes = passes
    let environment = DialedLinkEnvironment(
      signIn: Self.signIn, exchanges: link.exchanges, metrics: link.gateway.metrics,
      signedIn: { passes.add() }, timings: timings)
    let made = Mutex<(DialedLinkHandle, HeldWrites)?>(nil)
    channel = try await NIOAsyncTestingChannel { channel in
      let held = HeldWrites()
      let link = DialedLink(environment: environment, eventLoop: channel.eventLoop)
      try channel.pipeline.syncOperations.addHandlers([held, link])
      made.withLock { $0 = (link.handle, held) }
    }
    (handle, held) = try #require(made.withLock { $0 })
    try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
    if started { handle.start() }
  }

  var signedIns: Int { passes.count }
  var metrics: MetricRegistry { link.gateway.metrics }

  /// Sends `message` from the coordinator, unmasked as a server sends it.
  func send(_ message: LinkMessage) async throws { try await send(bytes: Array(try message.encoded())) }

  /// Sends `bytes` as one binary message from the coordinator.
  func send(bytes: [UInt8]) async throws { try await send(serverFrame(.binary, bytes)) }

  func send(_ frame: WebSocketFrame) async throws { try await channel.writeInbound(frame) }

  /// Reads the sign-in and answers it 200.
  func signIn() async throws {
    #expect(try await next() == .signIn(Self.signIn))
    try await send(.signInAnswer(LinkReply(status: 200, body: Data())))
    try await eventually { signedIns == 1 }
  }

  /// The next frame the link wrote, waited for no longer than ``testWaitLimit``.
  func nextFrame() async throws -> WebSocketFrame {
    let channel = channel
    return try await value(of: Task { try await channel.waitForOutboundWrite(as: WebSocketFrame.self) })
  }

  /// The next link message the link wrote, each with a mask key, as a client masks every frame: the encoder masks its
  /// data on the wire.
  func next() async throws -> LinkMessage {
    let frame = try await nextFrame()
    #expect(frame.opcode == .binary && frame.fin && frame.maskKey != nil)
    return try LinkMessage(decoding: Data(frame.data.readableBytesView), sentBy: .dialer)
  }

  /// The next link message the link wrote that is not a ping it asked.
  func nextPastPings() async throws -> LinkMessage {
    while true {
      let message = try await next()
      guard case .ping(_, .ask) = message else { return message }
    }
  }

  /// The close the link wrote next, its code and nothing else, once it has closed; nil for one with no code.
  func closeCode() async throws -> UInt16? {
    let frame = try await nextFrame()
    #expect(frame.opcode == .connectionClose && frame.maskKey != nil)
    var data = frame.data
    let code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    #expect(data.readableBytes == 0)
    try await closed()
    return code
  }

  /// Waits for the link's connection to close.
  func closed() async throws {
    let closed = channel.closeFuture
    try await value(of: Task { try await closed.get() })
  }

  /// How the link ended.
  func ended() async throws -> LinkEnd {
    let ended = handle.ended
    return try await value(of: Task { try await ended.get() })
  }

  func advance(by seconds: Int64) async { await channel.testingEventLoop.advanceTime(by: .seconds(seconds)) }

  func nothingWritten() async throws -> Bool {
    try await channel.readOutbound(as: WebSocketFrame.self) == nil
  }

  /// Takes writes again, or no more of them.
  func writable(_ writable: Bool) {
    channel.isWritable = writable
    channel.pipeline.fireChannelWritabilityChanged()
  }

  /// The last `autoRead` the link set on its channel, nil when it set none.
  var autoRead: Bool? {
    channel.options.last { $0.option is ChannelOptions.Types.AutoReadOption }?.value as? Bool
  }
}

/// A count other tasks add to.
final class Tally: Sendable {
  private let value = Mutex(0)
  var count: Int { value.withLock { $0 } }
  func add() { value.withLock { $0 += 1 } }
}

/// A frame from the coordinator: unmasked unless `masked`, with `bytes` as its payload.
func serverFrame(
  _ opcode: WebSocketOpcode, _ bytes: [UInt8], fin: Bool = true, masked: Bool = false, rsv1: Bool = false
) -> WebSocketFrame {
  var data = ByteBuffer(bytes: bytes)
  let key: WebSocketMaskingKey? = masked ? [0x12, 0x34, 0x56, 0x78] : nil
  if let key { data.webSocketMask(key) }
  return WebSocketFrame(fin: fin, rsv1: rsv1, opcode: opcode, maskKey: key, data: data)
}

/// A close frame's payload: `code`, then `text`.
func closePayload(_ code: UInt16, _ text: String = "") -> [UInt8] {
  [UInt8(code >> 8), UInt8(code & 0xff)] + Array(text.utf8)
}

/// A hello whose origin byte is neither origin, as the codec cannot make one.
func helloOfUnknownOrigin(_ requestID: UInt64) -> [UInt8] {
  [LinkMessageKind.hello.rawValue] + withUnsafeBytes(of: requestID.bigEndian) { Array($0) } + [9]
}
