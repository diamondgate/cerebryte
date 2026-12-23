import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The control API listener's deadline for reading a request whole, and the connection closed when a request is
// answered before it has all arrived (docs/operations.md, "Connection limits").

/// A request whose body never arrives whole: `POST /jobs` reads its body before it answers.
private let unfinishedSubmission =
  "POST /jobs HTTP/1.1\r\nHost: localhost\r\nContent-Type: \(signedObjectMediaType)\r\nContent-Length: 100000\r\n\r\n"

private let api = ["listener": "api"]

/// The application `serve` runs over `coordinator`, with the connection settings given, logging to `log`, run for
/// `body` with the port it listens on.
private func servingAPI(
  _ coordinator: Coordinator, _ settings: ConnectionSettings, log: CapturedLog = CapturedLog(),
  _ body: (_ port: Int) async throws -> Void
) async throws {
  let logger = Logger(label: "test") { _ in log }
  let listening = Mutex<Int?>(nil)
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, clockGuard: coordinator.clockGuard,
    alerts: alertSink(logger, metrics: coordinator.queue.metrics), configuration: .init(port: 0),
    connectionSettings: settings, logger: logger,
    onServerRunning: { port in listening.withLock { $0 = port } })
  try await serving(application, listening: listening, body)
}

private func settings(requestReadSeconds: Int64, maximum: Int64 = ConnectionSettings().maximum)
  -> ConnectionSettings
{
  var settings = ConnectionSettings()
  settings.requestReadSeconds = requestReadSeconds
  settings.maximum = maximum
  return settings
}

/// The `listener_read_deadline` lines `log` holds, each a warning.
private func deadlineLines(_ log: CapturedLog) -> [Logger.Metadata] {
  log.all.filter { $0.1 == "listener_read_deadline" }.map { level, _, metadata in
    #expect(level == .warning)
    return metadata
  }
}

/// A request sent a byte at a time keeps restarting the idle timeout, but not the read deadline: its connection is
/// closed once the deadline has passed since its first byte. Each closing is counted; one is logged per window, with
/// those not logged since the last.
@Test(.timeLimit(.minutes(1))) func aRequestBodyTrickledPastTheReadDeadlineIsClosed() async throws {
  let coordinator = try Coordinator()
  let metrics = coordinator.queue.metrics
  let log = CapturedLog()
  try await servingAPI(coordinator, settings(requestReadSeconds: 1), log: log) { port in
    // The deadline runs from when the listener reads the head, after it was sent.
    var sent = ContinuousClock.now
    try await trickle([
      startedRequest(unfinishedSubmission, to: port), startedRequest(unfinishedSubmission, to: port),
    ])
    #expect(ContinuousClock.now - sent >= .seconds(1))
    #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == 2)
    #expect(deadlineLines(log) == [["listener": "api", "request_read_seconds": "1", "suppressed": "0"]])

    coordinator.fleet.clock.advance(by: Double(RequestReadDeadline.logWindowSeconds))
    sent = ContinuousClock.now
    try await trickle([startedRequest(unfinishedSubmission, to: port)])
    #expect(ContinuousClock.now - sent >= .seconds(1))
    #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == 3)
    try await eventually { metrics.value(MetricCatalog.listenerConnections, api) == 0 }
  }
  #expect(
    deadlineLines(log) == [
      ["listener": "api", "request_read_seconds": "1", "suppressed": "0"],
      ["listener": "api", "request_read_seconds": "1", "suppressed": "1"],
    ])
}

/// Slow clients holding most of a full listener's connections are closed at the deadline while they still send, so
/// `GET /health` waiting behind them is answered. A connection idle between requests is not cut off by the deadline:
/// only the idle timeout closes it.
@Test(.timeLimit(.minutes(1))) func healthIsAnsweredWhileSlowClientsHoldMostConnections() async throws {
  let coordinator = try Coordinator()
  let metrics = coordinator.queue.metrics
  try await servingAPI(coordinator, settings(requestReadSeconds: 2, maximum: 16)) { port in
    let idle = try await heldConnection(to: port)
    let sent = ContinuousClock.now
    var slow: [RawConnection] = []
    for _ in 1...15 { slow.append(try await startedRequest(unfinishedSubmission, to: port)) }
    try await eventually { metrics.value(MetricCatalog.listenerConnections, api) == 16 }

    let waiting = WaitingRequest(to: port)
    let trickling = Task { [slow] in try await trickle(slow) }
    #expect(try await waiting.status() == .ok)
    try await value(of: trickling)
    #expect(ContinuousClock.now - sent >= .seconds(2))
    #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == 15)
    #expect(try await idle.get("/health").status == .ok)
    for client in [idle, waiting.client] { try await client.shutdown() }
  }
}

/// Answered before its body has arrived, a request's connection is closed once the answer is written, rather than
/// read on until the deadline. The answer says so.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("POST /nope HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100000\r\n\r\npartial", "404"),
    (
      "POST /jobs HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 100000\r\n\r\npartial",
      "415"
    ),
  ])
func aRequestAnsweredBeforeItsBodyHasArrivedClosesItsConnection(request: String, status: String) async throws
{
  let coordinator = try Coordinator()
  let metrics = coordinator.queue.metrics
  try await servingAPI(coordinator, settings(requestReadSeconds: 60)) { port in
    let connection = try await startedRequest(request, to: port)
    let answer = try await connection.receive(within: .seconds(10)) { _ in false }
    #expect(answer.closed)
    let text = String(decoding: answer.bytes, as: UTF8.self)
    #expect(text.hasPrefix("HTTP/1.1 \(status) "), "\(text)")
    #expect(text.lowercased().contains("\r\nconnection: close\r\n"), "\(text)")
  }
  #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
}

/// A request answered early whose body had all arrived leaves its connection open for the next.
@Test(.timeLimit(.minutes(1))) func aRequestAnsweredEarlyAfterItsBodyArrivedKeepsItsConnection() async throws
{
  let coordinator = try Coordinator()
  try await servingAPI(coordinator, settings(requestReadSeconds: 60)) { port in
    let connection = try await startedRequest(
      "POST /nope HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nwhole", to: port)
    let refused = try await connection.receive(within: testWaitLimit) { $0.contains(Array("\r\n\r\n".utf8)) }
    #expect(String(decoding: refused.bytes, as: UTF8.self).hasPrefix("HTTP/1.1 404 "))
    #expect(!String(decoding: refused.bytes, as: UTF8.self).lowercased().contains("connection: close"))
    #expect(try await connection.write("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    let health = try await connection.receive(within: testWaitLimit) {
      $0.contains(Array("HTTP/1.1 200 ".utf8))
    }
    #expect(!health.closed)
  }
}

/// A large body that arrives within the deadline, over many reads, is served, and its connection stays open.
@Test(.timeLimit(.minutes(1))) func aLargeBodyWithinTheReadDeadlineIsServed() async throws {
  let coordinator = try Coordinator()
  let spec = try coordinator.fleet.jobSpec(payload: Data(repeating: 0x61, count: 600 << 10))
  #expect((512 << 10..<1 << 20).contains(spec.count))
  try await servingAPI(coordinator, settings(requestReadSeconds: 1)) { port in
    let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    client.connect()
    let submitted = try await client.post(
      "/jobs", headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: spec))
    #expect(submitted.status == .created)
    #expect(try await client.get("/health").status == .ok)
    try await client.shutdown()
  }
  #expect(coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
}

/// A claim's request has all arrived before it waits for work, so the read deadline does not cut off the wait for
/// its answer.
@Test(.timeLimit(.minutes(1))) func aLongPollWaitingForItsAnswerOutlastsTheReadDeadline() async throws {
  let coordinator = try Coordinator(sleeper: ContinuousClock())
  let heartbeat = try coordinator.fleet.heartbeat()
  let claim = try coordinator.fleet.claim(waitSeconds: 3)
  let app = try coordinator.application(.init(port: 0), connectionSettings: settings(requestReadSeconds: 1))
  try await app.test(.live) { client in
    _ = try await client.post("/nodes/heartbeat", heartbeat)
    let started = ContinuousClock.now
    #expect(try await client.post("/attempts/claim", claim).status == .noContent)
    #expect(ContinuousClock.now - started >= .seconds(3))
  }
  #expect(coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
}

// MARK: - Raw connections

/// A connection to the listener on `port` that has sent `request` whole.
private func startedRequest(_ request: String, to port: Int) async throws -> RawConnection {
  let connection = try RawConnection(port: port)
  #expect(try await connection.write(request))
  return connection
}

/// Sends a byte on each of `connections` every 100 ms until the listener has closed them all. Fails past the tests'
/// bound.
private func trickle(_ connections: [RawConnection]) async throws {
  let started = ContinuousClock.now
  var open = connections
  while !open.isEmpty {
    guard ContinuousClock.now - started < testWaitLimit else { throw StillOpen() }
    var stillOpen: [RawConnection] = []
    for connection in open {
      guard try await connection.write(" "), !connection.isClosed() else { continue }
      stillOpen.append(connection)
    }
    open = stillOpen
    if !open.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
  }
}

/// Connections the listener had not closed within the tests' bound.
private struct StillOpen: Error {}

/// Bytes the listener had not taken within the tests' bound.
private struct Unsent: Error {}

#if canImport(Glibc)
  private let streamSocket = Int32(SOCK_STREAM.rawValue)
  private let noSignal = Int32(MSG_NOSIGNAL)
#else
  private let streamSocket = SOCK_STREAM
  private let noSignal: Int32 = 0
#endif

/// A connection to a loopback listener that sends exactly the bytes it is given, when it is given them, as no HTTP
/// client would: a request trickled a byte at a time, or one left unfinished. Used by one task at a time.
private final class RawConnection: Sendable {
  private let descriptor: Int32

  init(port: Int) throws { descriptor = try Self.connected(to: port) }

  deinit { close(descriptor) }

  /// A nonblocking socket connected to `port` on 127.0.0.1.
  private static func connected(to port: Int) throws -> Int32 {
    let descriptor = socket(AF_INET, streamSocket, 0)
    guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    #if canImport(Darwin)
      var on: Int32 = 1
      setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    #endif
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard connected == 0, fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0 else {
      let code = errno
      close(descriptor)
      throw POSIXError(.init(rawValue: code) ?? .EIO)
    }
    return descriptor
  }

  /// Sends all of `text` as the socket takes it; false once the listener has closed the connection.
  func write(_ text: String) async throws -> Bool {
    let bytes = Array(text.utf8)
    var sent = 0
    let started = ContinuousClock.now
    while sent < bytes.count {
      let count = bytes[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, noSignal) }
      if count > 0 {
        sent += count
        continue
      }
      guard errno == EAGAIN || errno == EWOULDBLOCK else { return false }
      guard ContinuousClock.now - started < testWaitLimit else { throw Unsent() }
      try await Task.sleep(for: .milliseconds(1))
    }
    return true
  }

  /// One read of what has arrived: the bytes, and whether the listener has closed the connection. Nothing when
  /// nothing has arrived and it is open.
  private func readOnce() -> (bytes: [UInt8], closed: Bool) {
    var buffer = [UInt8](repeating: 0, count: 16 << 10)
    let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
    if count > 0 { return (Array(buffer.prefix(count)), false) }
    if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return ([], false) }
    // An orderly close, or a reset: a listener that closes with bytes of the request still unread resets.
    return ([], true)
  }

  /// Whether the listener has closed the connection; what has arrived meanwhile is dropped.
  func isClosed() -> Bool {
    while true {
      let read = readOnce()
      if read.closed { return true }
      if read.bytes.isEmpty { return false }
    }
  }

  /// What arrives until `done` holds of it, the listener closes the connection, or `timeout` passes.
  func receive(within timeout: Duration, until done: ([UInt8]) -> Bool) async throws -> (
    bytes: [UInt8], closed: Bool
  ) {
    var bytes: [UInt8] = []
    let started = ContinuousClock.now
    while ContinuousClock.now - started < timeout {
      let read = readOnce()
      bytes += read.bytes
      if read.closed || done(bytes) { return (bytes, read.closed) }
      if read.bytes.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    }
    return (bytes, false)
  }
}
