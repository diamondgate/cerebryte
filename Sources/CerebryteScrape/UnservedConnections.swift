import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import HummingbirdCore
import Logging
import NIOCore
import Synchronization

/// A listener's connections, set up and served as `base` sets them up and serves them, but for one the server
/// accepted and never handed over to be served, which is closed instead (docs/operations.md, "Connection limits").
///
/// The server wraps each connection it accepts with a writer that must be finished before it is let go: one let go
/// unfinished stops the process, in release builds too ("Deinited NIOAsyncWriter without calling finish()"). Its
/// accept loop hands each connection over to be served, which finishes the writer. Once the loop has ended, as the
/// listener stops, whether shut down gracefully or with the task that runs it canceled, a connection the server
/// accepted meanwhile is let go without being handed over. Here such a connection keeps what `base` set it up as,
/// its writer or the writer it will be given, until the connection has closed, and is counted in
/// `listener_connections_unserved_total` and logged as `listener_connection_unserved`.
struct ClosingUnservedConnections<Base: ServerChildChannel>: ServerChildChannel {
  let base: Base
  let unserved: UnservedConnections

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<AcceptedConnection<Base.Value>> {
    let setUp = base.setup(channel: channel, logger: logger).map { [unserved] in
      AcceptedConnection($0, unserved: unserved)
    }
    // The server neither makes active nor closes a connection that could not be set up: closed here, it is not left
    // open with no one to close it.
    setUp.whenFailure { _ in channel.close(promise: nil) }
    return setUp
  }

  func handle(value: AcceptedConnection<Base.Value>, logger: Logger) async {
    await base.handle(value: value.serve(), logger: logger)
  }
}

/// A connection the server accepted, until it is handed over to be served; closed if it is let go before.
final class AcceptedConnection<Connection: ServerChildChannelValue>: ServerChildChannelValue {
  private let connection: Connection
  private let unserved: UnservedConnections
  private let served = Mutex(false)

  init(_ connection: Connection, unserved: UnservedConnections) {
    self.connection = connection
    self.unserved = unserved
  }

  var channel: any Channel { connection.channel }

  /// The connection, handed over to be served: whoever serves it finishes its writer.
  func serve() -> Connection {
    served.withLock { $0 = true }
    return connection
  }

  deinit {
    guard !served.withLock({ $0 }) else { return }
    unserved.record()
    // Closing the connection finishes its writer by the time the close is done: NIO's handler finishes it as the
    // connection goes inactive, or as its handlers are removed if it never became active. Until then it is held
    // here, so it is not let go unfinished, as it would be once the server made the connection active.
    let connection = self.connection
    connection.channel.close(promise: nil)
    connection.channel.closeFuture.whenComplete { _ in withExtendedLifetime(connection) {} }
  }
}

/// One listener's connections closed unserved: each counted, and logged at most once per window.
public final class UnservedConnections: Sendable {
  /// Seconds between two `listener_connection_unserved` lines of one listener; the connections between are counted.
  static let logWindowSeconds: Int64 = 60

  let listener: ListenerLabel
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let window = Mutex(EventWindow(seconds: UnservedConnections.logWindowSeconds))

  /// - Parameters:
  ///   - clock: wall time for the log's window.
  public init(listener: ListenerLabel, metrics: MetricRegistry, clock: any WallClock, logger: Logger) {
    self.listener = listener
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
  }

  func record() {
    metrics.increment(MetricCatalog.listenerConnectionsUnservedTotal, labels: [LabelValue(listener)])
    let now = wholeSeconds(clock.now())
    guard let suppressed = window.withLock({ $0.admit(listener.rawValue, at: now) }) else { return }
    logger.info(
      "listener_connection_unserved",
      metadata: ["listener": "\(listener.rawValue)", "suppressed": "\(suppressed)"])
  }
}

extension HTTPServerBuilder {
  /// HTTP/1.1 as `http1(configuration:)` serves it, bounded as
  /// ``serving(_:closingUnserved:closingStalled:cappingPeers:)`` bounds a listener's connections.
  public static func http1(
    configuration: HTTP1Channel.Configuration, closingUnserved unserved: UnservedConnections,
    closingStalled stalls: WriteStalls, cappingPeers peers: PeerConnectionLimit? = nil
  ) -> HTTPServerBuilder {
    serving(
      { HTTP1Channel(responder: $0, configuration: configuration) }, closingUnserved: unserved,
      closingStalled: stalls, cappingPeers: peers)
  }

  /// The connections `channel` sets up and serves for the server's responder, with each connection accepted but never
  /// handed over to be served closed and recorded in `unserved` (``ClosingUnservedConnections``), each from a peer past
  /// its limit in `peers` closed unserved, when there is a limit (``LimitingPeerConnections``), and each whose answers
  /// are delivered too slowly or wait too long closed and recorded in `stalls` (``ClosingStalledConnections``).
  package static func serving<Channel: ServerChildChannel>(
    _ channel: @escaping @Sendable (@escaping HTTPChannelHandler.Responder) -> Channel,
    closingUnserved unserved: UnservedConnections, closingStalled stalls: WriteStalls,
    cappingPeers peers: PeerConnectionLimit? = nil
  ) -> HTTPServerBuilder {
    .init { responder in
      ClosingUnservedConnections(
        base: LimitingPeerConnections(
          base: ClosingStalledConnections(base: channel(responder), stalls: stalls), peers: peers),
        unserved: unserved)
    }
  }
}
