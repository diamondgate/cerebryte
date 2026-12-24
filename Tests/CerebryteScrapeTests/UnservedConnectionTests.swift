import CerebryteMetrics
import CerebryteTestSupport
import Dispatch
import Hummingbird
import HummingbirdCore
import HummingbirdTesting
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import NIOPosix
import ServiceLifecycle
import Synchronization
import Testing

@testable import CerebryteScrape

// A connection a listener accepted as it stopped, never handed over to be served: closed, and the process carries
// on stopping, instead of being stopped by the writer it let go unfinished (docs/operations.md, "Connection limits").

/// Holds each connection between the server accepting it and setting it up, until the test lets it through: as a
/// loaded machine can hold one that arrives as the listener stops, until its accept loop has ended.
private final class HeldConnections: Sendable {
  private let held = Mutex<[EventLoopPromise<Void>]>([])

  /// The connections held now.
  var count: Int { held.withLock { $0.count } }

  func hold(_ channel: any Channel) -> EventLoopFuture<Void> {
    let release = channel.eventLoop.makePromise(of: Void.self)
    held.withLock { $0.append(release) }
    return release.futureResult
  }

  func letThrough() {
    let released = held.withLock { held in
      defer { held = [] }
      return held
    }
    for release in released { release.succeed(()) }
  }
}

/// Sets each connection up as `base` does, once `held` lets it through.
private struct HeldSetup<Base: ServerChildChannel>: ServerChildChannel {
  let base: Base
  let held: HeldConnections

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Base.Value> {
    held.hold(channel).flatMap { base.setup(channel: channel, logger: logger) }
  }

  func handle(value: Base.Value, logger: Logger) async { await base.handle(value: value, logger: logger) }
}

/// A listener serving `GET /` as the listeners do, through ``ClosingUnservedConnections``, with each connection held
/// before it is set up; its connections counted in a registry of its own.
private final class HeldListener: Sendable {
  let held = HeldConnections()
  let log = CapturedLog()
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  /// The listening socket, once it listens.
  let listening = Mutex<(any Channel)?>(nil)

  func application() -> some ApplicationProtocol {
    let router = Router()
    router.get("/") { _, _ in "served" }
    let log = self.log
    let logger = Logger(label: "test") { _ in log }
    let clock = ManualClock(1_700_000_000)
    let unserved = UnservedConnections(listener: .scrape, metrics: metrics, clock: clock, logger: logger)
    let held = self.held
    return Application(
      router: router,
      server: HTTPServerBuilder { responder in
        ClosingUnservedConnections(
          base: HeldSetup(base: HTTP1Channel(responder: responder), held: held), unserved: unserved)
      },
      configuration: .init(
        address: .hostname("127.0.0.1", port: 0),
        availableConnectionsDelegate: ConnectionLimit(
          listener: .scrape, maximum: 8, metrics: metrics, clock: clock, logger: logger)),
      onServerRunning: { channel in self.listening.withLock { $0 = channel } },
      logger: logger)
  }

  /// Waits for the listener to listen, serves one request on a connection of its own, then connects once more and
  /// waits until that connection is held; gives back that connection and the listening socket.
  func connectionHeldAfterOneServed() async throws -> (held: any Channel, listening: any Channel) {
    try await eventually { listening.withLock { $0 } != nil }
    let socket = try #require(listening.withLock { $0 })
    let port = try #require(socket.localAddress?.port)
    let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    client.connect()
    let answer = Task { try await client.get("/") }
    try await eventually { held.count == 1 }
    held.letThrough()
    #expect(try await value(of: answer).status == .ok)
    try await client.shutdown()

    let late = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .connect(host: "127.0.0.1", port: port).get()
    try await eventually { held.count == 1 }
    return (late, socket)
  }

  /// Once the listening socket has closed, lets the held connection through, by when the accept loop has ended, and
  /// checks the listener closes it: counted closed and unserved, and logged. The one served is not counted.
  func checkHeldConnectionClosed(_ late: any Channel, listening socket: any Channel) async throws {
    try await value(of: Task { try await socket.closeFuture.get() })
    held.letThrough()
    try await value(of: Task { try await late.closeFuture.get() })
    try await eventually { metrics.value(MetricCatalog.listenerConnections, ["listener": "scrape"]) == 0 }
    #expect(metrics.value(MetricCatalog.listenerConnectionsUnservedTotal, ["listener": "scrape"]) == 1)
    #expect(log.lines("listener_connection_unserved") == [["listener": "scrape", "suppressed": "0"]])
  }
}

/// A connection accepted as the listener's task is canceled, as when another service of the process fails, is
/// closed unserved once the accept loop has ended; the listener's task ends, and the process with it carries on.
@Test(.timeLimit(.minutes(1))) func aConnectionAcceptedAsTheListenerIsCanceledIsClosed() async throws {
  let listener = HeldListener()
  let application = listener.application()
  let running = Task { try await application.run() }
  defer { running.cancel() }
  let (late, socket) = try await listener.connectionHeldAfterOneServed()
  running.cancel()
  try await value(of: running)
  try await listener.checkHeldConnectionClosed(late, listening: socket)
}

/// A connection accepted as the listener shuts down gracefully, as on SIGTERM or SIGINT, is closed unserved once the
/// accept loop has ended; the listener's service ends.
@Test(.timeLimit(.minutes(1))) func aConnectionAcceptedAsTheListenerShutsDownIsClosed() async throws {
  let listener = HeldListener()
  let group = ServiceGroup(
    configuration: .init(
      services: [listener.application()], logger: Logger(label: "test") { _ in CapturedLog() }))
  let running = Task { try await group.run() }
  defer { running.cancel() }
  let (late, socket) = try await listener.connectionHeldAfterOneServed()
  await group.triggerGracefulShutdown()
  try await value(of: running)
  try await listener.checkHeldConnectionClosed(late, listening: socket)
}

/// A connection let go unserved, as the server lets go one it accepted once its accept loop has ended, is closed,
/// whether the server makes it active after or had made it active before: either way its writer, let go unfinished,
/// would stop the process. Each is counted, and logged at most once per window, with the connections not logged
/// since.
@Test(.timeLimit(.minutes(1))) func aConnectionLetGoUnservedIsClosedWhetherOrNotItIsActive() throws {
  let log = CapturedLog()
  let clock = ManualClock(1_700_000_000)
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let connections = ClosingUnservedConnections(
    base: HTTP1Channel(responder: { _, _, _ in }),
    unserved: UnservedConnections(listener: .api, metrics: metrics, clock: clock, logger: logger))
  let address = try SocketAddress(ipAddress: "127.0.0.1", port: 1)

  /// Whether a connection set up and let go unserved is closed. The server makes a connection active once it has
  /// registered it, if it is still open: `activeFirst` makes it active before it is let go.
  func isClosedOnceLetGo(activeFirst: Bool) -> Bool {
    let channel = EmbeddedChannel()
    var closed = false
    channel.closeFuture.assumeIsolated().whenComplete { _ in closed = true }
    do {
      let setUp = connections.setup(channel: channel, logger: logger)
      if activeFirst { withExtendedLifetime(setUp) { channel.connect(to: address, promise: nil) } }
    }
    // What the loop was handed meanwhile, the end of a close among it.
    channel.embeddedEventLoop.run()
    if !activeFirst, !closed { channel.connect(to: address, promise: nil) }
    return closed && !channel.isActive
  }

  #expect(isClosedOnceLetGo(activeFirst: false))
  #expect(isClosedOnceLetGo(activeFirst: true))
  #expect(log.lines("listener_connection_unserved") == [["listener": "api", "suppressed": "0"]])
  clock.advance(by: Double(UnservedConnections.logWindowSeconds))
  #expect(isClosedOnceLetGo(activeFirst: false))
  #expect(
    log.lines("listener_connection_unserved") == [
      ["listener": "api", "suppressed": "0"], ["listener": "api", "suppressed": "1"],
    ])
  #expect(metrics.value(MetricCatalog.listenerConnectionsUnservedTotal, ["listener": "api"]) == 3)
}

/// A connection let go unserved off its event loop once active, as the server lets go of one that its own loop has
/// made active meanwhile, is held until its close is done, which finishes its writer: however long its loop takes to
/// close it, the writer is not let go unfinished.
@Test(.timeLimit(.minutes(1))) func aConnectionLetGoUnservedOnceActiveIsHeldUntilItHasClosed() async throws {
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let connections = ClosingUnservedConnections(
    base: HTTP1Channel(responder: { _, _, _ in }),
    unserved: UnservedConnections(
      listener: .api, metrics: metrics, clock: ManualClock(1_700_000_000),
      logger: Logger(label: "test") { _ in CapturedLog() }))
  let channel = NIOAsyncTestingChannel()
  let busy = DispatchSemaphore(value: 0)
  do {
    let setUp = try await channel.testingEventLoop.executeInContext {
      connections.setup(channel: channel, logger: Logger(label: "test"))
    }.get()
    try await channel.connect(to: try SocketAddress(ipAddress: "127.0.0.1", port: 1))
    // The loop kept busy until the connection has been let go, so it closes the connection only after.
    channel.eventLoop.execute { _ = busy.wait(timeout: .now() + .seconds(30)) }
    withExtendedLifetime(setUp) {}
  }
  busy.signal()
  try await value(of: Task { try await channel.closeFuture.get() })
  #expect(!channel.isActive)
  #expect(metrics.value(MetricCatalog.listenerConnectionsUnservedTotal, ["listener": "api"]) == 1)
}

/// A connection handed over to be served is left to whoever serves it: let go once served, it is not taken for one
/// let go unserved.
@Test(.timeLimit(.minutes(1))) func aConnectionHandedOverIsLeftToWhoeverServesIt() async throws {
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let connections = ClosingUnservedConnections(
    base: HTTP1Channel(responder: { _, _, _ in }),
    unserved: UnservedConnections(
      listener: .api, metrics: metrics, clock: ManualClock(1_700_000_000), logger: logger))
  let channel = NIOAsyncTestingChannel()
  do {
    let setUp = try await channel.testingEventLoop.executeInContext {
      connections.setup(channel: channel, logger: logger)
    }.get()
    try await channel.connect(to: try SocketAddress(ipAddress: "127.0.0.1", port: 1))
    let serving = Task { () async throws in await connections.handle(value: setUp, logger: logger) }
    // Serving ends once the connection closes.
    try await channel.close()
    try await value(of: serving)
  }
  #expect(log.lines("listener_connection_unserved").isEmpty)
  #expect(metrics.value(MetricCatalog.listenerConnectionsUnservedTotal, ["listener": "api"]) == nil)
}

/// A child channel whose setup fails, as one can on a connection already closed.
private struct FailingSetup: ServerChildChannel {
  struct Failed: Error {}

  func setup(
    channel: any Channel, logger: Logger
  ) -> EventLoopFuture<NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>> {
    channel.eventLoop.makeFailedFuture(Failed())
  }

  func handle(value: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>, logger: Logger) async {}
}

/// A connection that could not be set up is closed: the server neither makes it active nor closes it. It was never
/// accepted whole, so it is not counted or logged as one let go unserved.
@Test(.timeLimit(.minutes(1))) func aConnectionThatCouldNotBeSetUpIsClosed() {
  let log = CapturedLog()
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let logger = Logger(label: "test") { _ in log }
  let connections = ClosingUnservedConnections(
    base: FailingSetup(),
    unserved: UnservedConnections(
      listener: .api, metrics: metrics, clock: ManualClock(1_700_000_000), logger: logger))
  let channel = EmbeddedChannel()
  var closed = false
  channel.closeFuture.assumeIsolated().whenComplete { _ in closed = true }
  _ = connections.setup(channel: channel, logger: logger)
  channel.embeddedEventLoop.run()
  #expect(closed)
  #expect(metrics.value(MetricCatalog.listenerConnectionsUnservedTotal, ["listener": "api"]) == nil)
  #expect(log.lines("listener_connection_unserved").isEmpty)
}

/// Whether `application`'s server sets its connections up through ``ClosingUnservedConnections``, with the per-peer
/// limit inside it (``LimitingPeerConnections``) and the bound on stalled answers inside that
/// (``ClosingStalledConnections``). Building the server binds nothing.
private func closesConnectionsLetGoUnserved(_ application: some ApplicationProtocol) throws -> Bool {
  let server = try application.server.buildServer(
    configuration: .init(), eventLoopGroup: application.eventLoopGroup, logger: Logger(label: "test"),
    responder: { _, _, _ in })
  return server
    is Server<ClosingUnservedConnections<LimitingPeerConnections<ClosingStalledConnections<HTTP1Channel>>>>
}

/// The scrape listener, the coordinator's and the worker's alike, closes a connection it lets go unserved.
@Test(.timeLimit(.minutes(1))) func theScrapeListenerClosesConnectionsLetGoUnserved() throws {
  #expect(try closesConnectionsLetGoUnserved(try Scene().application()))
}
