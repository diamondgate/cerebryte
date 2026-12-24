import CerebryteCoordinator
import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import Synchronization
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#endif

// The control API listener's connection limit, and the descriptors the coordinator holds back beside its listeners
// (docs/operations.md, "Connection limits").

/// `serve` refuses the descriptors already open, its listeners' sockets and limits, each limit with its burst of 3,
/// and the reserve when they could need more descriptors than the process may open; the scrape listener counts when
/// there is one.
@Test(.timeLimit(.minutes(1))) func serveChecksEachListenerAndTheReserveAgainstTheDescriptorLimit() throws {
  let settings = ConnectionSettings()
  let alone = try #require(throws: DescriptorBudget.Exceeded.self) {
    try settings.checkDescriptors(scrape: nil, in: .init(open: 37, limit: 232))
  }
  #expect(alone.needed == 37 + 1 + 128 + 3 + 64)
  try settings.checkDescriptors(scrape: nil, in: .init(open: 37, limit: 233))

  let withScrape = try #require(throws: DescriptorBudget.Exceeded.self) {
    try settings.checkDescriptors(scrape: ScrapeSettings(), in: .init(open: 37, limit: 244))
  }
  #expect(withScrape.needed == 37 + 1 + 128 + 3 + 1 + 8 + 3 + 64)
  try settings.checkDescriptors(scrape: ScrapeSettings(), in: .init(open: 37, limit: 245))
}

/// At its limit the API listener stops accepting: the next connection waits unanswered until one it holds closes,
/// and the ones it holds are still served. Each pause is counted; one is logged per window, with the pauses not
/// logged since the last.
@Test(.timeLimit(.minutes(1))) func anAPIListenerAtItsLimitLeavesTheNextConnectionWaiting() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  var settings = ConnectionSettings()
  settings.maximum = 16
  let metrics = coordinator.queue.metrics
  let listener = ["listener": "api"]
  @Sendable func pauses() -> Double? { metrics.value(MetricCatalog.listenerAcceptPausedTotal, listener) }
  @Sendable func limitLines() -> [Logger.Metadata] {
    log.all.filter { $0.1 == "listener_connection_limit" }.map { level, _, metadata in
      #expect(level == .warning)
      return metadata
    }
  }
  let logger = Logger(label: "test") { _ in log }
  let listening = Mutex<Int?>(nil)
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, clockGuard: coordinator.clockGuard, alerts: alertSink(logger, metrics: metrics),
    configuration: .init(port: 0), connectionSettings: settings, logger: logger,
    onServerRunning: { port in listening.withLock { $0 = port } })
  try await serving(application, listening: listening) { port in
    var held: [TestClient] = []
    for _ in 1...16 { held.append(try await heldConnection(to: port)) }
    try await eventually { pauses() == 1 }
    #expect(metrics.value(MetricCatalog.listenerConnections, listener) == 16)

    let waiting = WaitingRequest(to: port)
    try await Task.sleep(for: .milliseconds(500))
    #expect(!waiting.answered)
    #expect(try await held[0].get("/health").status == .ok)

    try await held.removeLast().shutdown()
    #expect(try await waiting.status() == .ok)
    // Accepting it filled the listener again: a second pause, within the first's window, so counted only.
    try await eventually { pauses() == 2 }
    #expect(limitLines().count == 1)

    coordinator.fleet.clock.advance(by: Double(ConnectionLimit.logWindowSeconds))
    try await held.removeLast().shutdown()
    let next = WaitingRequest(to: port)
    #expect(try await next.status() == .ok)
    try await eventually { pauses() == 3 }
    for client in held + [waiting.client, next.client] { try await client.shutdown() }
  }
  #expect(
    limitLines() == [
      ["listener": "api", "connections_max": "16", "suppressed": "0"],
      ["listener": "api", "connections_max": "16", "suppressed": "1"],
    ])
}

#if os(macOS)
  /// The descriptors `serve` with `arguments` counted as already open when it refused to start under
  /// `descriptorLimit`, and those it said it needed.
  private func refusedServe(
    _ arguments: [String], descriptorLimit: Int64
  ) async throws -> (open: Int64, needed: Int64) {
    let process = try launchServe(arguments, descriptorLimit: descriptorLimit)
    let ended = try await #require(throws: LaunchedExecutable.Ended.self) {
      try await process.lines { _ in false }
    }
    #expect(ended.status != 0)
    let refusal =
      #/the (\d+) descriptors already open, .* need (\d+) open descriptors; this process may open (\d+) /#
    let match = try #require(ended.output.firstMatch(of: refusal), "\(ended.output)")
    #expect(Int64(match.3) == descriptorLimit)
    return (try #require(Int64(match.1)), try #require(Int64(match.2)))
  }

  /// `serve` under a descriptor limit that its default listener and reserve could outgrow does not start, and says
  /// why. It counts the descriptors already open once its event loops exist: one each on macOS, a loop for each
  /// core.
  @Test(.timeLimit(.minutes(1))) func serveDoesNotStartWhenItsListenerCouldOutgrowItsDescriptorLimit()
    async throws
  {
    let refused = try await refusedServe([], descriptorLimit: 194)
    #expect(refused.open >= Int64(ProcessInfo.processInfo.activeProcessorCount))
    #expect(refused.needed == refused.open + 1 + 128 + 3 + 64)
  }

  /// `serve` refused for its descriptor limit changes nothing in its state directory: the check comes before the
  /// scrape token is made and the database is opened. The scrape listener's address is never bound.
  @Test(.timeLimit(.minutes(1))) func aServeRefusedForItsDescriptorLimitLeavesItsStateDirectoryAsItWas()
    async throws
  {
    let serve = try serveStateDirectory()
    let before = try contents(ofDirectory: serve.state)
    let process = try launchServe(["--metrics-listen", "127.0.0.1:1"], in: serve, descriptorLimit: 194)
    let ended = try await #require(throws: LaunchedExecutable.Ended.self) {
      try await process.lines { _ in false }
    }
    #expect(ended.status != 0)
    #expect(ended.output.contains("this process may open 194 (RLIMIT_NOFILE)"))
    #expect(try contents(ofDirectory: serve.state) == before)
  }

  /// The descriptors `pid` has open.
  private func openDescriptors(of pid: Int32) throws -> Int {
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { throw POSIXError(.init(rawValue: errno) ?? .ESRCH) }
    let stride = MemoryLayout<proc_fdinfo>.stride
    // Room for a few opened since the size was read.
    var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
    let read = descriptors.withUnsafeMutableBytes {
      proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
    }
    guard read > 0 else { throw POSIXError(.init(rawValue: errno) ?? .ESRCH) }
    return Int(read) / stride
  }

  /// A real `serve` whose listener is full, under a descriptor limit of exactly what it counted as open, its limit,
  /// its burst and its reserve: it starts, and the connections take no more than the limit and its burst, so the
  /// reserve stays free for the database and the logs. The held connections are still served, a read of the
  /// database among them, and those waiting are served as held ones close.
  @Test(.timeLimit(.minutes(1))) func aFullListenerLeavesTheReserveFreeAndKeepsServing() async throws {
    let maximum: Int64 = 16
    let reserved: Int64 = 32
    // Refused under a reserve no limit below it could hold, `serve` says what it counts as open.
    let probe = try await refusedServe(
      ["--connections-max", "\(maximum)", "--descriptors-reserved", "1024"], descriptorLimit: 1_024)
    // Its listening socket, its connections up to the limit and the burst, and the reserve.
    let limit = probe.open + 1 + maximum + Int64(ConnectionLimit.burstOvershoot) + reserved
    let (process, port) = try await launchListening(on: "127.0.0.1") { port in
      try launchServe(
        ["--connections-max", "\(maximum)", "--descriptors-reserved", "\(reserved)"], port: port,
        descriptorLimit: limit)
    }
    let idle = try openDescriptors(of: process.processIdentifier)
    var held: [TestClient] = []
    for _ in 1...maximum { held.append(try await heldConnection(to: port)) }
    let waiting = (1...4).map { _ in WaitingRequest(to: port) }
    try await Task.sleep(for: .milliseconds(500))
    #expect(waiting.allSatisfy { !$0.answered })
    let full = try openDescriptors(of: process.processIdentifier)
    #expect(full - idle <= Int(maximum) + ConnectionLimit.burstOvershoot, "\(idle) open idle, \(full) full")
    #expect(try await held[0].get("/health").status == .ok)
    // Written as the API writes ids, so the queue looks the request up in the database before it can say there is
    // none: another spelling is refused before any lookup.
    let unknown = UUID().uuidString.lowercased()
    #expect(try await held[1].get("/enrollment/requests/\(unknown)/response").status == .notFound)

    // Two closing let the waiting in: in one read, so in a burst that can take the listener past its limit.
    for client in held.suffix(2) { try await client.shutdown() }
    try await eventually { waiting.filter(\.answered).count >= 2 }
    let refilled = try openDescriptors(of: process.processIdentifier)
    #expect(
      refilled - idle <= Int(maximum) + ConnectionLimit.burstOvershoot, "\(idle) idle, \(refilled) refilled")
    try await process.lines { lines in
      lines.contains {
        $0.message == "listener_connection_limit"
          && $0.metadata == ["listener": "api", "connections_max": "16", "suppressed": "0"]
      }
    }
    for client in held.prefix(Int(maximum) - 2) + waiting.map(\.client) { try await client.shutdown() }
  }
#endif

/// The API listener, with `settings`, run until `body` returns; `body` is given its port.
private func servingAPI(
  _ coordinator: Coordinator, _ settings: ConnectionSettings, log: CapturedLog,
  exemptingPeers: @escaping @Sendable (SocketAddress) -> Bool, _ body: (_ port: Int) async throws -> Void
) async throws {
  let listening = Mutex<Int?>(nil)
  let application = try coordinator.application(
    .init(port: 0), log: log, connectionSettings: settings,
    onServerRunning: { socket in listening.withLock { $0 = socket.localAddress?.port } },
    exemptingPeers: exemptingPeers)
  try await serving(application, listening: listening, body)
}

/// Past `connections_per_peer_max`, a peer's next connection to the API listener is closed unanswered, while the
/// ones it holds are still served. The refusal is counted and logged. Loopback peers are limited here as the test's
/// connections come from loopback.
@Test(.timeLimit(.minutes(1))) func theAPIListenerClosesAPeersConnectionPastItsLimit() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  var settings = ConnectionSettings()
  settings.perPeerMaximum = 2
  let metrics = coordinator.queue.metrics
  try await servingAPI(coordinator, settings, log: log, exemptingPeers: { _ in false }) { port in
    let held = [try await heldConnection(to: port), try await heldConnection(to: port)]
    let refused = try RawConnection(port: port)
    let ended = try await refused.receive(within: testWaitLimit) { _ in false }
    #expect(ended.bytes.isEmpty)
    #expect(ended.ending != .open)
    for client in held {
      #expect(try await client.get("/health").status == .ok)
      try await client.shutdown()
    }
  }
  #expect(metrics.value(MetricCatalog.listenerPeerLimitRefusedTotal, ["listener": "api"]) == 1)
  #expect(
    log.all.filter { $0.1 == "listener_peer_limit" }.map { [$0.0.rawValue: $0.2] } == [
      ["warning": ["listener": "api", "connections_per_peer_max": "2", "suppressed": "0"]]
    ])
}

/// As `serve` runs it, the API listener leaves loopback peers to its own limit: with the per-peer limit at its
/// least, every connection from loopback is still served.
@Test(.timeLimit(.minutes(1))) func theAPIListenerDoesNotLimitLoopbackPeers() async throws {
  let coordinator = try Coordinator()
  var settings = ConnectionSettings()
  // The least it may be.
  settings.perPeerMaximum = 2
  let metrics = coordinator.queue.metrics
  try await servingAPI(
    coordinator, settings, log: CapturedLog(), exemptingPeers: PeerConnectionLimit.isLoopback
  ) { port in
    var held: [TestClient] = []
    for _ in 1...(2 * settings.perPeerMaximum) { held.append(try await heldConnection(to: port)) }
    for client in held {
      #expect(try await client.get("/health").status == .ok)
      try await client.shutdown()
    }
  }
  #expect(metrics.value(MetricCatalog.listenerPeerLimitRefusedTotal, ["listener": "api"]) == nil)
}
