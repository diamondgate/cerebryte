import CerebryteMetrics
import CerebryteTestSupport
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Synchronization
import Testing

@testable import CerebryteScrape

// A listener's limit on the connections one peer address holds open (docs/operations.md, "Connection limits"): first
// the limit on its own, then on a listener's real connections.

/// A limit of `maximum` connections a peer, counted in a registry of its own and logged to a log of its own.
private struct Peers {
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let clock = ManualClock(1_700_000_000)
  let log = CapturedLog()
  let limit: PeerConnectionLimit

  /// Every peer limited, loopback ones too, unless `exemptingLoopback`.
  init(maximum: Int64, exemptingLoopback: Bool = false) {
    let log = self.log
    let logger = Logger(label: "test") { _ in log }
    limit =
      exemptingLoopback
      ? PeerConnectionLimit(listener: .api, maximum: maximum, metrics: metrics, clock: clock, logger: logger)
      : PeerConnectionLimit(
        listener: .api, maximum: maximum, metrics: metrics, clock: clock, logger: logger,
        exempting: { _ in false })
  }

  var refused: Double? { metrics.value(MetricCatalog.listenerPeerLimitRefusedTotal, ["listener": "api"]) }

  /// A connection from `address` port `port`, open, and whether the limit admits it.
  func connect(from address: String, port: Int = 50_000) throws -> (
    connection: EmbeddedChannel, admitted: Bool
  ) {
    let connection = try Self.connection(from: address, port: port)
    return (connection, limit.admit(connection))
  }

  /// A connection from `address` port `port`, open, not yet put to the limit.
  static func connection(from address: String, port: Int = 50_000) throws -> EmbeddedChannel {
    let connection = EmbeddedChannel()
    // Connecting sets the remote address to where it connects, so the peer's is set after.
    try connection.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
    connection.remoteAddress = try SocketAddress(ipAddress: address, port: port)
    return connection
  }
}

/// Connections a server could not set up: each setup fails.
private struct NotSetUp: ServerChildChannel {
  typealias Value = NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>

  struct Failed: Error {}

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
    channel.eventLoop.makeFailedFuture(Failed())
  }

  func handle(value: Value, logger: Logger) async {}
}

/// A peer at its limit has its next connection refused, whichever port it comes from, while another peer's are not.
/// Once one of its connections closes, it is admitted again. Each refusal is counted; one is logged per window, with
/// those not logged since the last.
@Test(.timeLimit(.minutes(1))) func aPeerAtItsLimitHasItsNextConnectionRefused() throws {
  let peers = Peers(maximum: 2)
  let held = try (1...2).map { try peers.connect(from: "192.0.2.1", port: 50_000 + $0) }
  #expect(held.map(\.admitted) == [true, true])
  #expect(try peers.connect(from: "192.0.2.1", port: 50_003).admitted == false)
  #expect(try peers.connect(from: "192.0.2.1", port: 50_004).admitted == false)
  #expect(try peers.connect(from: "192.0.2.2").admitted)
  #expect(try peers.connect(from: "2001:db8::1").admitted)
  #expect(peers.refused == 2)
  #expect(
    peers.log.lines("listener_peer_limit") == [
      ["listener": "api", "connections_per_peer_max": "2", "suppressed": "0"]
    ])
  #expect(peers.log.levels("listener_peer_limit") == [.warning])

  try held[0].connection.close().wait()
  held[0].connection.embeddedEventLoop.run()
  #expect(try peers.connect(from: "192.0.2.1").admitted)
  #expect(try peers.connect(from: "192.0.2.1").admitted == false)
  #expect(peers.log.lines("listener_peer_limit").count == 1)
  peers.clock.advance(by: Double(PeerConnectionLimit.logWindowSeconds))
  #expect(try peers.connect(from: "192.0.2.1").admitted == false)
  #expect(peers.refused == 4)
  #expect(
    peers.log.lines("listener_peer_limit").last == [
      "listener": "api", "connections_per_peer_max": "2", "suppressed": "2",
    ])
}

/// A peer is tracked only while it has a connection open: once its last one closes, the limit holds nothing for it.
@Test(.timeLimit(.minutes(1))) func aPeerIsTrackedOnlyWhileItHasAConnectionOpen() throws {
  let peers = Peers(maximum: 4)
  let first = try (1...2).map { try peers.connect(from: "192.0.2.1", port: 50_000 + $0).connection }
  let second = try peers.connect(from: "2001:db8::1").connection
  #expect(peers.limit.trackedPeers == 2)
  for connection in [first[0], second] {
    try connection.close().wait()
    connection.embeddedEventLoop.run()
  }
  #expect(peers.limit.trackedPeers == 1)
  try first[1].close().wait()
  first[1].embeddedEventLoop.run()
  #expect(peers.limit.trackedPeers == 0)
}

/// A connection admitted that the server then cannot set up is closed unserved, and its place released: its peer,
/// at its limit with it, is admitted again.
@Test(.timeLimit(.minutes(1))) func aConnectionAdmittedButNotSetUpReleasesItsPlace() throws {
  let peers = Peers(maximum: 1)
  let log = peers.log
  let logger = Logger(label: "test") { _ in log }
  let connections = ClosingUnservedConnections(
    base: LimitingPeerConnections(base: NotSetUp(), peers: peers.limit),
    unserved: UnservedConnections(listener: .api, metrics: peers.metrics, clock: peers.clock, logger: logger))
  let connection = try Peers.connection(from: "192.0.2.1")
  let setUp = connections.setup(channel: connection, logger: logger)
  connection.embeddedEventLoop.run()
  #expect(throws: NotSetUp.Failed.self) { try setUp.wait() }
  #expect(!connection.isActive)
  #expect(peers.limit.trackedPeers == 0)
  #expect(try peers.connect(from: "192.0.2.1").admitted)
  #expect(peers.refused == nil)
}

/// Loopback peers share one address, whoever runs them, so the limit leaves them to the listener's own: however many
/// connections they hold, none is refused. A loopback address mapped into IPv6 is loopback too; any other address,
/// mapped or not, is limited.
@Test(.timeLimit(.minutes(1))) func loopbackPeersAreNotLimited() throws {
  let peers = Peers(maximum: 2, exemptingLoopback: true)
  for address in ["127.0.0.1", "127.1.2.3", "::1", "::ffff:127.0.0.1"] {
    let admitted = try (1...4).map { try peers.connect(from: address, port: 50_000 + $0).admitted }
    #expect(admitted == [true, true, true, true], "\(address)")
  }
  for address in ["192.0.2.1", "::ffff:192.0.2.9", "2001:db8::1", "::2", "128.0.0.1"] {
    let admitted = try (1...3).map { try peers.connect(from: address, port: 50_000 + $0).admitted }
    #expect(admitted == [true, true, false], "\(address)")
  }
  #expect(peers.refused == 5)
}

/// A listener serving `GET /` as the listeners do, its connections set up through the limit, which here limits
/// loopback peers too, as the test's connections come from loopback.
private final class LimitedListener: Sendable {
  let log = CapturedLog()
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let listening = Mutex<Int?>(nil)

  func application(maximum: Int64) -> some ApplicationProtocol {
    let router = Router()
    router.get("/") { _, _ in "served" }
    let log = self.log
    let logger = Logger(label: "test") { _ in log }
    let clock = ManualClock(1_700_000_000)
    return Application(
      router: router,
      server: .http1(
        configuration: .init(),
        closingUnserved: UnservedConnections(listener: .api, metrics: metrics, clock: clock, logger: logger),
        closingStalled: WriteStalls(
          listener: .api, allowanceSeconds: 30, minimumBytesPerSecond: 16 << 10, maximumWaitSeconds: 300,
          metrics: metrics, clock: clock, logger: logger),
        cappingPeers: PeerConnectionLimit(
          listener: .api, maximum: maximum, metrics: metrics, clock: clock, logger: logger,
          exempting: { _ in false })),
      configuration: .init(
        address: .hostname("127.0.0.1", port: 0),
        availableConnectionsDelegate: ConnectionLimit(
          listener: .api, maximum: 16, metrics: metrics, clock: clock, logger: logger)),
      onServerRunning: { channel in self.listening.withLock { $0 = channel.localAddress?.port } },
      logger: logger)
  }

  var connections: Double? { metrics.value(MetricCatalog.listenerConnections, ["listener": "api"]) }
}

/// A connection from a peer at its limit is closed unanswered, while the ones it holds are still served; once one of
/// them closes, the peer is served on a new one.
@Test(.timeLimit(.minutes(1))) func aListenerClosesAConnectionPastItsPeersLimitUnanswered() async throws {
  let listener = LimitedListener()
  let application = listener.application(maximum: 2)
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listener.listening.withLock { $0 } != nil }
  let port = try #require(listener.listening.withLock { $0 })
  let request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
  @Sendable func served(_ connection: RawConnection) async throws -> Bool {
    guard try await connection.write(request) else { return false }
    let answer = try await connection.receive(within: testWaitLimit) {
      String(decoding: $0, as: UTF8.self).hasSuffix("served")
    }
    return String(decoding: answer.bytes, as: UTF8.self).hasPrefix("HTTP/1.1 200")
  }

  var held = try [RawConnection(port: port), RawConnection(port: port)]
  for connection in held { #expect(try await served(connection)) }
  let refused = try RawConnection(port: port)
  let ended = try await refused.receive(within: testWaitLimit) { _ in false }
  #expect(ended.bytes.isEmpty)
  #expect(ended.ending != .open)
  #expect(listener.metrics.value(MetricCatalog.listenerPeerLimitRefusedTotal, ["listener": "api"]) == 1)
  try await eventually { listener.connections == 2 }
  for connection in held { #expect(try await served(connection)) }

  // A connection closes once let go, and the peer's count falls some time after. Until it has, a new connection is
  // refused, so one is tried until it is served.
  held.removeFirst()
  try await eventually { try await served(RawConnection(port: port)) }
  for connection in held { #expect(try await served(connection)) }
}
