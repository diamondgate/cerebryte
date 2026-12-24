import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import HummingbirdCore
import Logging
import NIOCore
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// A listener's limit on the connections one peer address holds open, beside its limit on all of them
/// (docs/operations.md, "Connection limits"), so no one caller can hold every connection the listener has. A
/// connection from a peer that holds the limit already is closed as soon as it is accepted, before it is served,
/// counted in `listener_peer_limit_refused_total` and logged as `listener_peer_limit` at most once per window.
///
/// Loopback peers are left out: every client on the listener's own host shares the one address, whoever runs it, so a
/// limit on it would only be a second limit on them all. The listener's own limit bounds them.
public final class PeerConnectionLimit: Sendable {
  /// Seconds between two `listener_peer_limit` lines of one listener; the refusals between are counted.
  static let logWindowSeconds: Int64 = 60

  private struct State {
    /// Connections open from each peer address limited, while it has any.
    var open: [String: Int64] = [:]
    var window = EventWindow(seconds: PeerConnectionLimit.logWindowSeconds)
  }

  /// What the limit answers for a connection.
  private enum Answer {
    case admitted
    /// Logged when `suppressed` is not nil.
    case refused(suppressed: Int?)
  }

  let listener: ListenerLabel
  let maximum: Int64
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let exempt: @Sendable (SocketAddress) -> Bool
  private let state = Mutex(State())

  /// - Parameters:
  ///   - clock: wall time for the log's window.
  public convenience init(
    listener: ListenerLabel, maximum: Int64, metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) {
    self.init(
      listener: listener, maximum: maximum, metrics: metrics, clock: clock, logger: logger,
      exempting: PeerConnectionLimit.isLoopback)
  }

  /// The limit, leaving out the peers `exempt` holds: loopback ones, unless a test limits them, as its connections
  /// come from loopback.
  package init(
    listener: ListenerLabel, maximum: Int64, metrics: MetricRegistry, clock: any WallClock, logger: Logger,
    exempting exempt: @escaping @Sendable (SocketAddress) -> Bool
  ) {
    self.listener = listener
    self.maximum = maximum
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
    self.exempt = exempt
  }

  /// Whether `address` is a loopback one: `127.0.0.0/8`, `::1`, or `127.0.0.0/8` mapped into IPv6.
  public static func isLoopback(_ address: SocketAddress) -> Bool {
    switch address {
    case .v4(let address):
      return UInt32(bigEndian: address.address.sin_addr.s_addr) >> 24 == 127
    case .v6(let address):
      let bytes = withUnsafeBytes(of: address.address.sin6_addr) { Array($0) }
      let loopback = [UInt8](repeating: 0, count: 15) + [1]
      let mapped: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]
      return bytes == loopback || (bytes.prefix(12).elementsEqual(mapped) && bytes[12] == 127)
    case .unixDomainSocket:
      return false
    }
  }

  /// Whether `connection` may be served: counted against its peer until it closes. False once its peer holds the
  /// limit, the refusal counted and logged. A connection whose peer address is not known counts against one peer
  /// with every other such connection.
  func admit(_ connection: any Channel) -> Bool {
    let peer = connection.remoteAddress
    if let peer, exempt(peer) { return true }
    let key = peer?.ipAddress ?? ""
    let now = wholeSeconds(clock.now())
    let answer = state.withLock { state -> Answer in
      guard state.open[key, default: 0] >= maximum else {
        state.open[key, default: 0] += 1
        return .admitted
      }
      return .refused(suppressed: state.window.admit(listener.rawValue, at: now))
    }
    guard case .refused(let suppressed) = answer else {
      connection.closeFuture.whenComplete { [self] _ in closed(from: key) }
      return true
    }
    metrics.increment(MetricCatalog.listenerPeerLimitRefusedTotal, labels: [LabelValue(listener)])
    if let suppressed {
      logger.warning(
        "listener_peer_limit",
        metadata: [
          "listener": "\(listener.rawValue)", "connections_per_peer_max": "\(maximum)",
          "suppressed": "\(suppressed)",
        ])
    }
    return false
  }

  /// The peers with a connection open, as the limit counts them.
  package var trackedPeers: Int { state.withLock { $0.open.count } }

  /// A connection from the peer `key` closed.
  private func closed(from key: String) {
    state.withLock { state in
      state.open[key, default: 1] -= 1
      if state.open[key] == 0 { state.open[key] = nil }
    }
  }
}

/// A listener's connections, set up and served as `base` sets them up and serves them, but for one whose peer holds
/// its limit already (``PeerConnectionLimit``), which fails to be set up, so it is closed unserved. With no limit,
/// every connection is set up.
struct LimitingPeerConnections<Base: ServerChildChannel>: ServerChildChannel {
  /// A connection refused for its peer's limit.
  struct PeerLimitReached: Error {}

  let base: Base
  let peers: PeerConnectionLimit?

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Base.Value> {
    if let peers, !peers.admit(channel) { return channel.eventLoop.makeFailedFuture(PeerLimitReached()) }
    return base.setup(channel: channel, logger: logger)
  }

  func handle(value: Base.Value, logger: Logger) async { await base.handle(value: value, logger: logger) }
}
