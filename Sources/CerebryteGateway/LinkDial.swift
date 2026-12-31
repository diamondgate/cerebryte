import CerebryteDeviceEnrollment
import CerebryteProtocol
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

/// Where the gateway dials its link: the coordinator's address, an IP address literal and a port, over plain HTTP by
/// design, as the link carries no authority (docs/spec/link.md, "Authority").
struct LinkTarget: Equatable, Sendable {
  /// The address, an IPv6 one without brackets.
  let host: String
  let port: Int

  init(host: String, port: Int) {
    self.host = host
    self.port = port
  }

  /// The coordinator at `address`, on port 80 when it names none, as a URL without one means.
  init(_ address: CoordinatorAddress) {
    let host = URLComponents(url: address.url, resolvingAgainstBaseURL: false)?.percentEncodedHost ?? ""
    let bracketed = host.hasPrefix("[") && host.hasSuffix("]")
    self.init(host: bracketed ? String(host.dropFirst().dropLast()) : host, port: address.url.port ?? 80)
  }

  /// The upgrade's `Host`, the address as a URL writes it, with the port: also what the logs name it by.
  var authority: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

/// How long the dialer waits before it dials again (docs/operations.md, "Gateway settings"): with full jitter, from
/// `link_retry_initial_seconds` up to a ceiling that doubles with each failure from it to `link_retry_max_seconds`;
/// for what something else must change first, the slow tier, from half of `link_retry_max_seconds` to all of it; or,
/// for a refusal only a change to the gateway or its configuration mends, the stopped tier, from
/// `link_retry_initial_seconds` to `link_retry_stopped_seconds`.
struct LinkBackoff: Sendable {
  enum Tier: String, Sendable {
    case normal
    case slow
    case stopped
  }

  let initial: Duration
  let maximum: Duration
  let stopped: Duration
  private var failures = 0

  init(_ settings: GatewaySettings) {
    initial = .seconds(settings.linkRetryInitialSeconds)
    maximum = .seconds(settings.linkRetryMaxSeconds)
    stopped = .seconds(settings.linkRetryStoppedSeconds)
  }

  /// The wait after one more failure, on `tier`. `random` gives a value in 0..<1.
  mutating func next(_ tier: Tier, random: () -> Double) -> Duration {
    defer { failures += 1 }
    switch tier {
    case .normal:
      let ceiling = min(maximum, initial * (1 << min(failures, 10)))
      return initial + (ceiling - initial) * random()
    case .slow:
      return maximum / 2 + (maximum / 2) * random()
    case .stopped:
      return initial + (stopped - initial) * random()
    }
  }

  /// Back to the first wait, once a link has held.
  mutating func reset() { failures = 0 }
}

/// The time the dialer reads and sleeps by: a monotonic clock, from when the dialer was made.
struct LinkTimer: Sendable {
  /// The time since the dialer was made.
  let elapsed: @Sendable () -> Duration
  let sleep: @Sendable (Duration) async throws -> Void

  init<C: Clock<Duration>>(_ clock: C) {
    let start = clock.now
    elapsed = { start.duration(to: clock.now) }
    sleep = { try await clock.sleep(for: $0) }
  }
}

/// What a dial came to, before any of the link was read.
enum LinkDial: Sendable {
  /// The connection was upgraded to the link, whose sign-in is sent.
  case linked(any Channel, DialedLinkHandle)
  /// No connection was made, or it was not answered within the upgrade's wait.
  case unreachable
  /// The coordinator answered other than `101`, as one without the link does, or with a `101` that does not upgrade.
  case notUpgraded
  /// The `101` named another subprotocol, or none.
  case subprotocolMismatch
}

/// Dials the link: connects, asks for the upgrade, and starts the link on a connection upgraded to it.
enum LinkDialing {
  /// How long a dial may take from connecting to its `101`, fixed.
  static let upgradeWait: TimeAmount = .seconds(10)

  /// The upgrade request, before NIO adds its `Connection`, `Upgrade` and WebSocket key and version.
  static func upgradeHead(_ target: LinkTarget) -> HTTPRequestHead {
    HTTPRequestHead(
      version: .http1_1, method: .GET, uri: Link.gatewayPath,
      headers: HTTPHeaders([
        ("Host", target.authority), ("Sec-WebSocket-Protocol", Link.subprotocol), ("Content-Length", "0"),
      ]))
  }

  /// Whether a `101` names the link's subprotocol, and only it, as NIO does not check.
  static func namesTheSubprotocol(_ response: HTTPResponseHead) -> Bool {
    response.headers[canonicalForm: "sec-websocket-protocol"] == [Substring(Link.subprotocol)]
  }

  /// Dials `target`, starting a link of `environment` on a connection upgraded to it.
  static func dial(
    _ target: LinkTarget, _ environment: DialedLinkEnvironment,
    group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
  ) async -> LinkDial {
    guard let address = try? SocketAddress(ipAddress: target.host, port: target.port) else {
      return .unreachable
    }
    let upgraded: EventLoopFuture<LinkDial>
    do {
      upgraded = try await ClientBootstrap(group: group)
        .connectTimeout(upgradeWait)
        .channelOption(.socketOption(.tcp_nodelay), value: 1)
        .channelOption(.socketOption(.so_keepalive), value: 1)
        .connect(to: address) { channel in
          channel.eventLoop.makeCompletedFuture { try upgrade(channel, target, environment) }
        }
    } catch {
      return .unreachable
    }
    do {
      let dial = try await upgraded.get()
      if case .linked(_, let handle) = dial { handle.start() }
      return dial
    } catch {
      return .unreachable
    }
  }

  /// Asks for the upgrade on `channel`, bounded by ``upgradeWait``: the connection is closed with no sign-in sent
  /// unless it upgrades to the link, naming its subprotocol.
  private static func upgrade(
    _ channel: any Channel, _ target: LinkTarget, _ environment: DialedLinkEnvironment
  ) throws -> EventLoopFuture<LinkDial> {
    let upgrader = NIOTypedWebSocketClientUpgrader<LinkDial>(
      maxFrameSize: LinkMessage.maximumCount, enableAutomaticErrorHandling: false,
      upgradePipelineHandler: { channel, response in
        guard namesTheSubprotocol(response) else {
          return channel.close().map { .subprotocolMismatch }.recover { _ in .subprotocolMismatch }
        }
        return channel.eventLoop.makeCompletedFuture {
          let link = DialedLink(environment: environment, eventLoop: channel.eventLoop)
          try channel.pipeline.syncOperations.addHandler(link)
          return .linked(channel, link.handle)
        }
      })
    var configuration = NIOUpgradableHTTPClientPipelineConfiguration(
      upgradeConfiguration: NIOTypedHTTPClientUpgradeConfiguration(
        upgradeRequestHead: upgradeHead(target), upgraders: [upgrader],
        notUpgradingCompletionHandler: { channel in
          channel.close().map { .notUpgraded }.recover { _ in .notUpgraded }
        }))
    // What the coordinator sends right behind its `101` is the link's.
    configuration.leftOverBytesStrategy = .forwardBytes
    let upgraded = try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(
      configuration: configuration)
    let wait = channel.eventLoop.scheduleTask(in: upgradeWait) { channel.close(promise: nil) }
    return upgraded.always { _ in wait.cancel() }.flatMapError { error in
      // A `101` that fails NIO's own checks, such as its accept value, upgrades nothing; a connection that closed
      // first, or was not answered in time, was not reached.
      let dial: LinkDial = error is NIOHTTPClientUpgradeError ? .notUpgraded : .unreachable
      return channel.close().map { dial }.recover { _ in dial }
    }
  }
}
