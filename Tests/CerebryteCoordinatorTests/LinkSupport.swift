import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Logging
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Synchronization
import Testing

@testable import CerebryteCoordinator

// A gateway link's handler on a testing channel, whose time moves only when a test moves it, and the gateway's side
// of it: the frames it sends and reads.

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

/// What the link told the coordinator: the links it let go and how often its signer's serving lapsed.
final class Reports: Sendable {
  private let state = Mutex((closed: 0, lapsed: 0))
  var closed: Int { state.withLock { $0.closed } }
  var lapsed: Int { state.withLock { $0.lapsed } }
  func close() { state.withLock { $0.closed += 1 } }
  func lapse() { state.withLock { $0.lapsed += 1 } }
}

/// Holds every sign-in check back until it is opened.
final class SignInGate: Sendable {
  private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

  func wait() async {
    await withCheckedContinuation { continuation in
      let resume = state.withLock { state in
        if !state.open { state.waiting.append(continuation) }
        return state.open
      }
      if resume { continuation.resume() }
    }
  }

  func open() {
    for continuation in state.withLock({ state in
      state.open = true
      defer { state.waiting = [] }
      return state.waiting
    }) { continuation.resume() }
  }
}

/// One link on a testing channel, its sign-in decided by `signIn`, held by default; `closed` and `servingLapsed` are
/// told as the coordinator would be, after the link's own reports. Links that share `instruments` count and log as
/// one coordinator's do; otherwise each has its own, counting into `metrics` and logging to `log`.
struct TestLink {
  let channel: NIOAsyncTestingChannel
  let handle: LinkHandle
  let held: HeldWrites
  let metrics: MetricRegistry
  let log: CapturedLog
  let reports = Reports()

  init(
    exchangesInFlight: Int = 2, queuedBytes: Int64 = 1 << 20,
    exchangeSeconds: Int64 = LinkSettings().exchangeSeconds, metrics: MetricRegistry = .forTests(),
    log: CapturedLog = CapturedLog(), instruments: LinkInstruments? = nil,
    signIn: @escaping @Sendable (Data, LinkHandle) async -> LinkSignInDecision = { _, _ in
      .held(signer: Fleet.linux, lapsesIn: nil)
    },
    closed: @escaping @Sendable (LinkHandle) -> Void = { _ in },
    servingLapsed: @escaping @Sendable () -> Void = {},
    ended: @escaping @Sendable (String, SessionID, String) -> Void = { _, _, _ in }
  ) async throws {
    self.metrics = metrics
    self.log = log
    let reports = reports
    let logger = Logger(label: "test") { _ in log }
    var environment = LinkEnvironment(
      settings: LinkSettings(),
      instruments: instruments
        ?? LinkInstruments(metrics: metrics, clock: ManualClock(Fleet.start), logger: logger),
      signIn: signIn,
      closed: { link in
        reports.close()
        closed(link)
      },
      servingLapsed: {
        reports.lapse()
        servingLapsed()
      }, ended: ended)
    environment.exchangesInFlight = exchangesInFlight
    environment.queuedBytes = queuedBytes
    environment.exchangeTime = .seconds(exchangeSeconds)
    let made = Mutex<(LinkHandle, HeldWrites)?>(nil)
    channel = try await NIOAsyncTestingChannel { [environment] channel in
      let held = HeldWrites()
      let link = LinkConnection(environment: environment, eventLoop: channel.eventLoop)
      try channel.pipeline.syncOperations.addHandlers([held, link])
      made.withLock { $0 = (link.handle, held) }
    }
    let (handle, held) = try #require(made.withLock { $0 })
    self.handle = handle
    self.held = held
    try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
  }

  /// Sends `message` from the gateway, masked as a gateway sends it.
  func send(_ message: LinkMessage) async throws {
    try await send(frame(.binary, Array(try message.encoded())))
  }

  func send(_ frame: WebSocketFrame) async throws { try await channel.writeInbound(frame) }

  /// Signs in and reads the sign-in's answer.
  func signIn() async throws {
    try await send(.signIn(Data("sign-in".utf8)))
    #expect(try await next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  }

  /// The next frame the link wrote, waited for no longer than ``testWaitLimit``, so a link that writes nothing fails
  /// the test instead of stalling the run.
  func nextFrame() async throws -> WebSocketFrame {
    let channel = channel
    return try await value(of: Task { try await channel.waitForOutboundWrite(as: WebSocketFrame.self) })
  }

  /// The next link message the link wrote.
  func next() async throws -> LinkMessage {
    let frame = try await nextFrame()
    #expect(frame.opcode == .binary && frame.fin && frame.maskKey == nil)
    return try LinkMessage(decoding: Data(frame.data.readableBytesView), sentBy: .listener)
  }

  /// The code of the close the link wrote next, once it has closed.
  func closeCode() async throws -> UInt16? { try await closePayload().code }

  /// The code and the text after it of the close the link wrote next, once it has closed.
  func closePayload() async throws -> (code: UInt16?, text: String) {
    let frame = try await nextFrame()
    #expect(frame.opcode == .connectionClose)
    var data = frame.data
    try await channel.closeFuture.get()
    let code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    return (code, data.readString(length: data.readableBytes) ?? "")
  }

  /// The code of the close the link wrote, past a sign-in's answer it may have written first.
  func closeCodeAfterAnyAnswer() async throws -> UInt16? {
    let frame = try await nextFrame()
    guard frame.opcode == .binary else {
      var data = frame.data
      try await channel.closeFuture.get()
      return data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    }
    #expect(
      try LinkMessage(decoding: Data(frame.data.readableBytesView), sentBy: .listener)
        == .signInAnswer(LinkReply(status: 200, body: Data())))
    return try await closeCode()
  }

  func advance(by seconds: Int64) async { await channel.testingEventLoop.advanceTime(by: .seconds(seconds)) }

  /// The last `autoRead` the link set on its channel, nil when it set none.
  var autoRead: Bool? {
    channel.options.last { $0.option is ChannelOptions.Types.AutoReadOption }?.value as? Bool
  }

  /// The next link message the link wrote that is not a ping it asked.
  func nextPastPings() async throws -> LinkMessage {
    while true {
      let message = try await next()
      guard case .ping(_, .ask) = message else { return message }
    }
  }

  func nothingWritten() async throws -> Bool {
    try await channel.readOutbound(as: WebSocketFrame.self) == nil
  }

  func closes(_ code: LinkCloseLabel) -> Double? {
    metrics.value(MetricCatalog.gatewayLinkClosesTotal, ["code": code.rawValue])
  }

  func exchanges(_ result: LinkExchangeResult) -> Double? {
    metrics.value(MetricCatalog.linkExchangesTotal, ["result": result.rawValue])
  }

  /// The `reason` of each `gateway_link_closed` line.
  var closeReasons: [String] {
    log.lines("gateway_link_closed").compactMap { $0["reason"]?.description }
  }
}

/// A frame from the gateway: masked, with `bytes` as its payload.
func frame(
  _ opcode: WebSocketOpcode, _ bytes: [UInt8], fin: Bool = true, masked: Bool = true, rsv1: Bool = false
) -> WebSocketFrame {
  var data = ByteBuffer(bytes: bytes)
  let key: WebSocketMaskingKey? = masked ? [0x12, 0x34, 0x56, 0x78] : nil
  if let key { data.webSocketMask(key) }
  return WebSocketFrame(fin: fin, rsv1: rsv1, opcode: opcode, maskKey: key, data: data)
}
