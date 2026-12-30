import CerebryteCore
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

@testable import CerebryteCoordinator
@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The coordinator listens on one IP address of its Mac, written literally: a loopback address, or one address beyond
// loopback, by the rules a client names its coordinator by (docs/operations.md, "Coordinator settings").

/// A loopback address keeps the listener to this Mac; the address of any one host beyond it is a direct listener,
/// held by an interface of the Mac.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("127.0.0.1", CoordinatorServer.ListenerHost.Scope.loopback), ("127.255.255.254", .loopback),
    ("127.0.0.0", .loopback), ("127.1.2.3", .loopback), ("::1", .loopback), ("0:0:0:0:0:0:0:1", .loopback),
    ("192.0.2.10", .direct), ("192.168.1.10", .direct), ("10.0.0.1", .direct), ("128.0.0.1", .direct),
    ("126.0.0.1", .direct), ("169.254.10.20", .direct), ("255.255.255.254", .direct),
    ("2001:db8::10", .direct),
    ("2001:DB8::10", .direct), ("fd00::1", .direct),
  ])
func oneAddressOfOneHostIsListenedOn(host: String, scope: CoordinatorServer.ListenerHost.Scope) throws {
  let held = InterfaceAddresses(held: [try #require(AddressLiteral(host))], broadcast: [])
  let listener = try CoordinatorServer.ListenerHost(host, interfaces: held)
  #expect(listener.host == host)
  #expect(listener.scope == scope)
}

/// Only an IP address written literally is listened on: a name, `localhost` among them, says nothing of which
/// interface it is, and shortened, numeric, zero-padded or bracketed forms are not taken, since readers disagree on
/// them. A zone id, a wildcard, and an address that is not one host's are each refused for what they are.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("localhost", CoordinatorServer.RefusedHost.Reason.notAnAddressLiteral), ("", .notAnAddressLiteral),
    ("coordinator.example", .notAnAddressLiteral), ("127.0.0", .notAnAddressLiteral),
    ("127.0.0.1.1", .notAnAddressLiteral), ("127.0.0.256", .notAnAddressLiteral),
    ("127.0.0.01", .notAnAddressLiteral), ("127.0.0.-1", .notAnAddressLiteral),
    ("127.0.0.+1", .notAnAddressLiteral), ("127.0.0.1 ", .notAnAddressLiteral),
    (" 127.0.0.1", .notAnAddressLiteral), ("0x7f.0.0.1", .notAnAddressLiteral),
    ("2130706433", .notAnAddressLiteral), ("192.168.001.005", .notAnAddressLiteral),
    ("127.0.0.١", .notAnAddressLiteral), ("[::1]", .notAnAddressLiteral),
    ("[2001:db8::10]", .notAnAddressLiteral), ("localhost%lo0", .notAnAddressLiteral),
    ("::1%lo0", .zoneID), ("127.0.0.1%lo0", .zoneID), ("fe80::1%en0", .zoneID), ("fe80::1%25en0", .zoneID),
    ("0.0.0.0", .everyInterface), ("::", .everyInterface), ("0:0:0:0:0:0:0:0", .everyInterface),
    ("0.1.2.3", .notOneHost), ("224.0.0.1", .notOneHost), ("239.255.255.250", .notOneHost),
    ("255.255.255.255", .notOneHost), ("ff02::1", .notOneHost), ("::ffff:127.0.0.1", .notOneHost),
    ("::ffff:192.168.1.10", .notOneHost), ("::192.168.1.10", .notOneHost),
  ])
func anythingButOneAddressOfOneHostIsRefused(host: String, reason: CoordinatorServer.RefusedHost.Reason) {
  #expect(throws: CoordinatorServer.RefusedHost(host: host, reason: reason)) {
    try CoordinatorServer.ListenerHost(host)
  }
}

/// An address of one host is listened on only when an interface of the Mac holds it: a listener bound to one it does
/// not hold fails to start, and one bound to a network's broadcast address, which no interface holds, hears nothing
/// meant for it. An address on a /32, whose interface gives it as its own broadcast address too, is the Mac's own all
/// the same, and is listened on.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("10.0.0.255", CoordinatorServer.RefusedHost.Reason.broadcast), ("10.0.0.9", .notHeld),
    ("127.0.0.2", .notHeld), ("2001:db8::11", .notHeld), ("::1", .notHeld),
  ])
func anAddressNoInterfaceHoldsIsRefused(host: String, reason: CoordinatorServer.RefusedHost.Reason) throws {
  let interfaces = InterfaceAddresses(
    held: try ["10.0.0.8", "198.51.100.7", "127.0.0.1", "2001:db8::10"].map {
      try #require(AddressLiteral($0))
    },
    broadcast: try ["10.0.0.255", "198.51.100.7"].map { try #require(AddressLiteral($0)) })
  #expect(throws: CoordinatorServer.RefusedHost(host: host, reason: reason)) {
    try CoordinatorServer.ListenerHost(host, interfaces: interfaces)
  }
  for held in ["10.0.0.8", "198.51.100.7"] {
    #expect(try CoordinatorServer.ListenerHost(held, interfaces: interfaces).scope == .direct, "\(held)")
  }
}

/// This Mac's own interfaces, read as they are: its loopback address is held, a documentation address and a
/// link-local address with no zone are not, and the broadcast address of a network it is on is refused as one.
@Test(.timeLimit(.minutes(1))) func theMacsOwnInterfacesSayWhatIsHeld() throws {
  #expect(try CoordinatorServer.ListenerHost("127.0.0.1").scope == .loopback)
  for host in ["192.0.2.10", "fe80::1"] {
    #expect(throws: CoordinatorServer.RefusedHost(host: host, reason: .notHeld)) {
      try CoordinatorServer.ListenerHost(host)
    }
  }
  if let direct = addressBeyondLoopback() {
    #expect(try CoordinatorServer.ListenerHost(direct).scope == .direct)
  }
  // An interface's link-local address is bound only with its zone id, so none is taken as held.
  let linkLocal = InterfaceAddresses.ofThisHost().held.filter { address in
    guard case .ipv6(let bytes) = address else { return false }
    return bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
  }
  #expect(linkLocal.isEmpty)
  if let broadcast = broadcastAddressOfThisHost() {
    #expect(throws: CoordinatorServer.RefusedHost(host: broadcast, reason: .broadcast)) {
      try CoordinatorServer.ListenerHost(broadcast)
    }
  }
}

/// Each refusal names the host it was given and says what the listener takes instead.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      CoordinatorServer.RefusedHost(host: "localhost", reason: .notAnAddressLiteral),
      "--host is localhost; give one IP address of this Mac, written out, such as 127.0.0.1, ::1 or 192.0.2.10: "
        + "names, localhost among them, are refused"
    ),
    (
      CoordinatorServer.RefusedHost(host: "", reason: .notAnAddressLiteral),
      "--host is empty; give one IP address of this Mac, written out, such as 127.0.0.1, ::1 or 192.0.2.10: "
        + "names, localhost among them, are refused"
    ),
    (
      CoordinatorServer.RefusedHost(host: "fe80::1%en0", reason: .zoneID),
      "--host is fe80::1%en0; an address with a zone id is refused: give one that needs none"
    ),
    (
      CoordinatorServer.RefusedHost(host: "0.0.0.0", reason: .everyInterface),
      "--host is 0.0.0.0, which listens on every interface; give the one address of this Mac to listen on"
    ),
    (
      CoordinatorServer.RefusedHost(host: "224.0.0.1", reason: .notOneHost),
      "--host is 224.0.0.1, which is not the address of one host: multicast and broadcast addresses, 0.0.0.0/8 "
        + "and IPv4 addresses written as IPv6 are refused"
    ),
    (
      CoordinatorServer.RefusedHost(host: "10.0.0.255", reason: .broadcast),
      "--host is 10.0.0.255, the broadcast address of a network of this Mac; give the Mac's own address on it"
    ),
    (
      CoordinatorServer.RefusedHost(host: "192.0.2.10", reason: .notHeld),
      "--host is 192.0.2.10, which no interface of this Mac holds: give the address of an interface that is up, "
        + "other than a link-local one, which needs a zone id"
    ),
  ] as [(CoordinatorServer.RefusedHost, String)])
func aRefusedHostSaysWhatTheListenerTakes(refusal: CoordinatorServer.RefusedHost, message: String) {
  #expect(refusal.description == message)
}

/// The application is made only for a host the listener takes, beyond loopback as on it, and held by an interface of
/// this Mac; building it binds nothing.
@Test(.timeLimit(.minutes(1)))
func theApplicationIsMadeOnlyForAHostTheListenerTakes() throws {
  let coordinator = try Coordinator()
  for refusal in [
    CoordinatorServer.RefusedHost(host: "0.0.0.0", reason: .everyInterface),
    CoordinatorServer.RefusedHost(host: "localhost", reason: .notAnAddressLiteral),
    CoordinatorServer.RefusedHost(host: "192.0.2.10", reason: .notHeld),
  ] {
    #expect(throws: refusal) { _ = try coordinator.application(.init(host: refusal.host)) }
  }
  _ = try coordinator.application(.init(host: "127.0.0.1"))
  if let direct = addressBeyondLoopback() { _ = try coordinator.application(.init(host: direct)) }
}

/// Once it listens, the API's listener logs `listener_started` with its scope, and never its address or port.
@Test(.timeLimit(.minutes(1))) func theLoopbackListenerLogsItsScopeOnceItListens() async throws {
  try await expectListenerStarted(on: "127.0.0.1", scope: "loopback")
}

@Test(
  .timeLimit(.minutes(1)),
  .enabled(if: addressBeyondLoopback() != nil, "this host has no address beyond loopback to listen on"))
func aDirectListenerLogsItsScopeOnceItListensAndAnswersThere() async throws {
  try await expectListenerStarted(on: try #require(addressBeyondLoopback()), scope: "direct")
}

/// Runs the application on `host`, port 0, and checks its start line and that it answers the health check there.
private func expectListenerStarted(on host: String, scope: String) async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let listening = Mutex<(any Channel)?>(nil)
  let application = try coordinator.application(
    .init(host: host, port: 0), log: log, onServerRunning: { socket in listening.withLock { $0 = socket } })
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listening.withLock { $0 } != nil }
  let port = try #require(listening.withLock { $0 }?.localAddress?.port)
  let started = log.all.filter { $0.1 == "listener_started" }
  #expect(started.map(\.0) == [.info])
  #expect(started.map(\.2) == [["listener": "api", "scope": "\(scope)"]])
  let client = TestClient(host: host, port: port, configuration: .init(timeout: .seconds(20)))
  client.connect()
  #expect(try await client.get("/health").status == .ok)
  try await client.shutdown()
}

/// Both of the coordinator's listeners, the control API's and the scrape listener, close a connection they let go
/// unserved (docs/operations.md, "Connection limits"); the API's serves the gateway link beside HTTP. Building their
/// servers binds nothing.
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
  #expect(try closesConnectionsLetGoUnserved(application, serving: GatewayLinkChannel.self))
  let scrape = application.services.compactMap { $0 as? any ApplicationProtocol }
  #expect(scrape.count == 1)
  for listener in scrape { #expect(try closesConnectionsLetGoUnserved(listener, serving: HTTP1Channel.self)) }
}

/// Whether `application`'s server sets its `Channel` connections up through ``ClosingUnservedConnections``, with the
/// per-peer limit inside it (``LimitingPeerConnections``) and the bound on stalled answers inside that
/// (``ClosingStalledConnections``).
private func closesConnectionsLetGoUnserved<Channel: ServerChildChannel>(
  _ application: some ApplicationProtocol, serving: Channel.Type
) throws -> Bool {
  let server = try application.server.buildServer(
    configuration: .init(), eventLoopGroup: application.eventLoopGroup, logger: Logger(label: "test"),
    responder: { _, _, _ in })
  return server
    is Server<ClosingUnservedConnections<LimitingPeerConnections<ClosingStalledConnections<Channel>>>>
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
