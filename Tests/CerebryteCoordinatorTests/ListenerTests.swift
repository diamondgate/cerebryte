import CerebryteCoordinator
import CerebryteJobs
import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdCore
import HummingbirdTesting
import Logging
import NIOCore
import ServiceLifecycle
import Synchronization
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The coordinator listens on loopback only, until it has a direct listener (docs/operations.md).

@Test(.timeLimit(.minutes(1)))
func onlyALiteralLoopbackAddressIsLoopback() {
  for host in ["127.0.0.1", "127.255.255.254", "127.0.0.0", "127.1.2.3", "::1"] {
    #expect(CoordinatorServer.isLoopback(host), "\(host)")
  }
  for host in [
    "0.0.0.0", "::", "192.168.1.10", "10.0.0.1", "128.0.0.1", "126.0.0.1", "localhost", "", "127.0.0",
    "127.0.0.1.1", "127.0.0.256", "127.0.0.01", "127.0.0.-1", "127.0.0.+1", "127.0.0.1 ", " 127.0.0.1",
    "0x7f.0.0.1", "2130706433", "[::1]", "::ffff:127.0.0.1", "0:0:0:0:0:0:0:1", "127.0.0.1%lo0", "::1%lo0",
    "127.0.0.١",
  ] {
    #expect(!CoordinatorServer.isLoopback(host), "\(host)")
  }
}

@Test(.timeLimit(.minutes(1)))
func theApplicationIsNotMadeForAnAddressOffLoopback() throws {
  let coordinator = try Coordinator()
  #expect(throws: CoordinatorServer.NonLoopbackHost(host: "0.0.0.0")) {
    _ = try coordinator.application(.init(host: "0.0.0.0"))
  }
  _ = try coordinator.application(.init(host: "::1"))
}

/// Both of the coordinator's listeners, the control API's and the scrape listener, close a connection they let go
/// unserved (docs/operations.md, "Connection limits"). Building their servers binds nothing.
@Test(.timeLimit(.minutes(1)))
func bothListenersCloseConnectionsLetGoUnserved() throws {
  let coordinator = try Coordinator()
  let state = try TemporaryDirectory()
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, clockGuard: coordinator.clockGuard,
    alerts: alertSink(Logger(label: "test"), metrics: coordinator.queue.metrics),
    configuration: .init(port: 0),
    scrape: .init(
      address: try ScrapeAddress(host: "127.0.0.1", port: 0),
      token: try ScrapeToken.loadOrCreate(inStateDirectory: state.path)))
  #expect(try closesConnectionsLetGoUnserved(application))
  let scrape = application.services.compactMap { $0 as? any ApplicationProtocol }
  #expect(scrape.count == 1)
  for listener in scrape { #expect(try closesConnectionsLetGoUnserved(listener)) }
}

/// Whether `application`'s server sets its connections up through ``ClosingUnservedConnections``, with the per-peer
/// limit inside it (``LimitingPeerConnections``) and the bound on stalled answers inside that
/// (``ClosingStalledConnections``).
private func closesConnectionsLetGoUnserved(_ application: some ApplicationProtocol) throws -> Bool {
  let server = try application.server.buildServer(
    configuration: .init(), eventLoopGroup: application.eventLoopGroup, logger: Logger(label: "test"),
    responder: { _, _, _ in })
  return server
    is Server<ClosingUnservedConnections<LimitingPeerConnections<ClosingStalledConnections<HTTP1Channel>>>>
}

/// The scrape listener is a listener of its own: the API's never serves the scrape, whatever a request presents, and
/// the scrape's serves nothing of the API.
@Test(.timeLimit(.minutes(1)))
func theScrapeAndTheAPIAreServedOnlyOnTheirOwnListeners() async throws {
  let coordinator = try Coordinator()
  let state = try TemporaryDirectory()
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  let bearer: HTTPFields = [
    .authorization:
      "Bearer \(try String(contentsOfFile: ScrapeToken.path(inStateDirectory: state.path), encoding: .utf8))"
  ]
  let scrapePort = Mutex<Int?>(nil)
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, clockGuard: coordinator.clockGuard,
    alerts: alertSink(Logger(label: "test"), metrics: coordinator.queue.metrics),
    configuration: .init(port: 0),
    scrape: .init(address: try ScrapeAddress(host: "127.0.0.1", port: 0), token: token),
    onScrapeListening: { port in scrapePort.withLock { $0 = port } })
  try await coordinator.queue.reportNodeMetrics(
    try coordinator.fleet.nodeMetrics(
      samples: [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)]))
  try await application.test(.live) { api in
    // The API's GET /metrics is the session read: no session, no answer, token or not.
    let onAPI = try await api.execute(uri: "/metrics", method: .get, headers: bearer)
    #expect(onAPI.status == .unauthorized)
    #expect(onAPI.problem?.reason == "session_required")
    #expect(try await api.execute(uri: "/health", method: .get).status == .ok)

    try await eventually { scrapePort.withLock { $0 } != nil }
    let port = try #require(scrapePort.withLock { $0 })
    #expect(port != api.port)
    let scrape = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    scrape.connect()
    let served = try await scrape.get("/metrics", headers: bearer)
    let refusedWithout = try await scrape.get("/metrics")
    var paths: [String: HTTPResponse.Status] = [:]
    for path in ["/health", "/jobs", "/metrics/text", "/sessions/responder", "/scheduling/tuning"] {
      paths[path] = try await scrape.get(path, headers: bearer).status
    }
    try await scrape.shutdown()
    #expect(served.status == .ok)
    #expect(served.headers[.contentType] == "text/plain; version=0.0.4")
    let text = served.body.map { String(buffer: $0) } ?? ""
    #expect(text.contains("# TYPE cerebryte_start_time_seconds gauge\n"))
    // A worker's report is scraped with the coordinator's own series, labeled with its node.
    #expect(text.contains("cerebryte_worker_attempts_running{node=\"mac-1\"} 1\n"))
    #expect(refusedWithout.status == .unauthorized)
    #expect(paths.values.allSatisfy { $0 == .notFound }, "\(paths)")
  }
}

/// Run as the coordinator runs it, the scrape listener binds the address it was given: it answers there, on the
/// port it reports, and not on the other family's loopback address. (HummingbirdTesting's live mode would bind its
/// own.)
@Test(.timeLimit(.minutes(1))) func theScrapeListenerBindsTheIPv4LoopbackAddressItIsGiven() async throws {
  try await expectScrapeBound(to: "127.0.0.1", notTo: ipv6LoopbackIsUsable ? "::1" : nil)
}

@Test(.timeLimit(.minutes(1)), .enabled(if: ipv6LoopbackIsUsable))
func theScrapeListenerBindsTheIPv6LoopbackAddressItIsGiven() async throws {
  try await expectScrapeBound(to: "::1", notTo: "127.0.0.1")
}

private func expectScrapeBound(to host: String, notTo other: String?) async throws {
  let state = try TemporaryDirectory()
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  let bearer: HTTPFields = [
    .authorization:
      "Bearer \(try String(contentsOfFile: ScrapeToken.path(inStateDirectory: state.path), encoding: .utf8))"
  ]
  let reported = Mutex<Int?>(nil)
  let application = try ScrapeListener.makeApplication(
    configuration: .init(address: try ScrapeAddress(host: host, port: 0), token: token),
    metrics: .forTests(), logger: Logger(label: "test"),
    onServerRunning: { port in reported.withLock { $0 = port } })
  let group = ServiceGroup(configuration: .init(services: [application], logger: Logger(label: "test")))
  try await withThrowingTaskGroup(of: Void.self) { tasks in
    tasks.addTask { try await group.run() }
    var failure: (any Error)?
    do {
      try await exerciseScrape(bearer: bearer, reported: reported, host: host, other: other)
    } catch {
      failure = error
    }
    await group.triggerGracefulShutdown()
    try await tasks.waitForAll()
    if let failure { throw failure }
  }
}

/// Reaches the listener on `host` with and without the token, and checks `other` cannot reach it.
private func exerciseScrape(bearer: HTTPFields, reported: borrowing Mutex<Int?>, host: String, other: String?)
  async throws
{
  try await eventually { reported.withLock { $0 } != nil }
  let port = try #require(reported.withLock { $0 })
  let client = TestClient(host: host, port: port, configuration: .init(timeout: .seconds(20)))
  client.connect()
  let refused = try await client.get("/metrics")
  let served = try await client.get("/metrics", headers: bearer)
  try await client.shutdown()
  #expect(refused.status == .unauthorized)
  #expect(served.status == .ok)
  guard let other else { return }
  let elsewhere = TestClient(host: other, port: port, configuration: .init(timeout: .seconds(20)))
  elsewhere.connect()
  await #expect(throws: (any Error).self) { _ = try await elsewhere.get("/metrics") }
  try? await elsewhere.shutdown()
}

/// Whether this host can use its IPv6 loopback address as these tests do: `::1` resolves as the listener's bind
/// resolves it (no hints) and as the test client's connect does (a TCP stream), and a socket binds it. A container
/// with no IPv6 address but loopback can bind `::1` and still fail to resolve it, as glibc's getaddrinfo then
/// answers EAI_ADDRFAMILY.
private let ipv6LoopbackIsUsable: Bool =
  resolvesIPv6Loopback(hinted: false) && resolvesIPv6Loopback(hinted: true)
  && bindsIPv6Loopback()

#if canImport(Glibc)
  private let streamSocket = Int32(SOCK_STREAM.rawValue)
#else
  private let streamSocket = SOCK_STREAM
#endif

private func resolvesIPv6Loopback(hinted: Bool) -> Bool {
  var hints = addrinfo()
  hints.ai_socktype = streamSocket
  hints.ai_protocol = Int32(IPPROTO_TCP)
  var found: UnsafeMutablePointer<addrinfo>?
  let result = hinted ? getaddrinfo("::1", "0", &hints, &found) : getaddrinfo("::1", "0", nil, &found)
  defer { if let found { freeaddrinfo(found) } }
  guard result == 0, let found else { return false }
  return found.pointee.ai_family == AF_INET6
}

private func bindsIPv6Loopback() -> Bool {
  let descriptor = socket(AF_INET6, streamSocket, 0)
  guard descriptor >= 0 else { return false }
  defer { close(descriptor) }
  var address = sockaddr_in6()
  #if canImport(Darwin)
    address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
  #endif
  address.sin6_family = sa_family_t(AF_INET6)
  address.sin6_addr = in6addr_loopback
  return withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
    }
  }
}

/// The API listener watches its listening socket for accept errors (docs/operations.md, "Accept errors"): one NIO
/// keeps the socket open on is counted and logged under the API listener, which goes on answering.
@Test(.timeLimit(.minutes(1)))
func theAPIListenerCountsAcceptErrorsAndServesOnARecoverableOne() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let listening = Mutex<(any Channel)?>(nil)
  let application = try coordinator.application(
    .init(port: 0), log: log, onServerRunning: { socket in listening.withLock { $0 = socket } })
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listening.withLock { $0 } != nil }
  let socket = try #require(listening.withLock { $0 })
  socket.pipeline.fireErrorCaught(IOError(errnoCode: ECONNABORTED, reason: "accept"))
  let metrics = coordinator.queue.metrics
  try await eventually {
    metrics.value(MetricCatalog.listenerAcceptErrorsTotal, ["listener": "api", "kind": "recoverable"]) == 1
  }
  let client = TestClient(
    host: "127.0.0.1", port: try #require(socket.localAddress?.port),
    configuration: .init(timeout: .seconds(20)))
  client.connect()
  #expect(try await client.get("/health").status == .ok)
  try await client.shutdown()
  let lines = log.all.filter { $0.1 == "listener_accept_error" }
  #expect(lines.map(\.0) == [.warning])
  #expect(
    lines.map(\.2) == [
      ["listener": "api", "errno": "\(ECONNABORTED)", "kind": "recoverable", "suppressed": "0"]
    ])
}
