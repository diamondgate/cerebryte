import CerebryteProtocol
import HummingbirdCore
import Logging
import NIOCore
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import NIOWebSocket

/// The control API listener's connections: HTTP/1.1 as the server serves it, but for a connection whose first request
/// asks for the gateway link, which is upgraded to it (docs/spec/link.md, "Transport").
///
/// - The upgrade is `GET /gateway/link`, a WebSocket upgrade, version 13, that offers the subprotocol
///   `cerebryte-link.v1`; it is answered `101` naming that subprotocol, and the connection is a link from then on
///   (``LinkConnection``). Any other request, an upgrade that fails, or one of another method, path or subprotocol, is
///   served as HTTP, so `/gateway/link` is answered as any path the API has no operation for. Only a connection's first
///   request can upgrade it.
/// - Until the first request is handed over to be served or upgrades, ``UpgradeWindow`` bounds the connection; then,
///   for HTTP, the read deadline, from the request's first byte, and the idle bound; for the link, its sign-in
///   deadline. The bounds on delivering answers hold for the connection's whole life.
struct GatewayLinkChannel: ServerChildChannel, HTTPChannelHandler {
  enum Upgrade: Sendable {
    case http(NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>)
    /// The link, which its handler serves until the connection closes.
    case link(any Channel)
  }

  struct Value: ServerChildChannelValue {
    let upgrade: EventLoopFuture<Upgrade>
    let channel: any Channel
  }

  let responder: HTTPChannelHandler.Responder
  let readDeadline: RequestReadDeadline.Closings
  let idle: ConnectionIdleBound.Closings
  let link: LinkEnvironment

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
    channel.eventLoop.makeCompletedFuture {
      let handlers = channel.pipeline.syncOperations
      let window = UpgradeWindow(readDeadline: readDeadline, idle: idle, upgrades: Self.upgrades)
      let upgrade = try handlers.configureUpgradableHTTPServerPipeline(
        configuration: pipelineConfiguration(
          handingOver: NIOLoopBound(window, eventLoop: channel.eventLoop), logger: logger))
      try handlers.addHandler(
        window, position: .after(try handlers.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self)))
      return Value(upgrade: upgrade, channel: channel)
    }
  }

  func handle(value: Value, logger: Logger) async {
    // A wait on a future does not end as its task is canceled, as the server's tasks are when it stops: the
    // connection is then told to stop as a graceful shutdown tells it, so each wait ends as the connection closes.
    await withTaskCancellationHandler {
      switch try? await value.upgrade.get() {
      case .http(let http): await handleHTTP(asyncChannel: http, logger: logger)
      case .link(let channel): try? await channel.closeFuture.get()
      // The connection closed, or failed, before its first request was handed over.
      case nil: value.channel.close(promise: nil)
      }
    } onCancel: {
      value.channel.pipeline.fireUserInboundEventTriggered(ChannelShouldQuiesceEvent())
    }
  }

  /// The HTTP pipeline, as the server's own HTTP/1.1 channel sets it, holding back the first request until it is
  /// handed over or upgraded, when `window` leaves it.
  private func pipelineConfiguration(
    handingOver window: NIOLoopBound<UpgradeWindow>, logger: Logger
  ) -> NIOUpgradableHTTPServerPipelineConfiguration<Upgrade> {
    let upgrader = NIOTypedWebSocketServerUpgrader<Upgrade>(
      maxFrameSize: LinkMessage.maximumCount, enableAutomaticErrorHandling: false,
      shouldUpgrade: { channel, head in
        channel.eventLoop.makeCompletedFuture {
          guard Self.asksForTheLink(head) else { return nil }
          _ = window.value.handOver()
          return HTTPHeaders([("Sec-WebSocket-Protocol", Link.subprotocol)])
        }
      },
      upgradePipelineHandler: { [link] channel, _ in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.addHandler(
            LinkConnection(environment: link, eventLoop: channel.eventLoop))
          return .link(channel)
        }
      })
    let upgrading = NIOTypedHTTPServerUpgradeConfiguration<Upgrade>(
      upgraders: [upgrader],
      notUpgradingCompletionHandler: { [readDeadline, idle] channel in
        channel.eventLoop.makeCompletedFuture {
          let readingSince = window.value.handOver()
          let handlers = channel.pipeline.syncOperations
          try handlers.addHandler(HTTP1ToHTTPServerCodec(secure: false))
          try handlers.addHandlers([
            RequestReadDeadline(closings: readDeadline, readingSince: readingSince),
            ConnectionIdleBound(closings: idle),
          ])
          // The idle bound is the listener's own, so the server's idle timeout is left unset.
          try handlers.addHandler(HTTPConnectionStateHandler(idleTimeout: nil, logger: logger))
          return .http(
            try NIOAsyncChannel(
              wrappingChannelSynchronously: channel,
              configuration: .init(isOutboundHalfClosureEnabled: true)))
        }
      })
    var configuration = NIOUpgradableHTTPServerPipelineConfiguration(upgradeConfiguration: upgrading)
    // As the server's HTTP/1.1 channel: requests are pipelined by the async channel, errors answered by the server,
    // and the answers' headers checked by HTTP types already.
    configuration.enablePipelining = false
    configuration.enableErrorHandling = false
    configuration.enableResponseHeaderValidation = false
    let decoder = HTTP1Channel.Configuration().httpDecoder
    configuration.decoderConfiguration.maxHeaderFieldSize = decoder.maxHeaderFieldSize
    configuration.decoderConfiguration.maxHeaderListSize = decoder.maxHeaderListSize
    configuration.decoderConfiguration.maxHeaderFieldCount = decoder.maxHeaderFieldCount
    return configuration
  }

  /// Whether `head` asks for the gateway link: `GET` of its path, offering its subprotocol.
  static func asksForTheLink(_ head: HTTPRequestHead) -> Bool {
    head.method == .GET && head.uri == Link.gatewayPath
      && head.headers[canonicalForm: "sec-websocket-protocol"].contains { $0 == Link.subprotocol }
  }

  /// Whether NIO's upgrade handler upgrades a first request of `head` to the link, as its own checks and the
  /// upgrader's tell: it asks for the link, as an upgrade to `websocket` that `Connection` names, with one key and
  /// version 13, and no body, a part of which fails an upgrade.
  static func upgrades(_ head: HTTPRequestHead) -> Bool {
    let headers = head.headers
    return asksForTheLink(head)
      && headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
      && headers[canonicalForm: "upgrade"].contains { $0.lowercased() == "websocket" }
      && headers[canonicalForm: "sec-websocket-key"].count == 1
      && headers[canonicalForm: "sec-websocket-version"] == ["13"]
      && headers["transfer-encoding"].isEmpty && headers["content-length"].allSatisfy { $0 == "0" }
  }
}
