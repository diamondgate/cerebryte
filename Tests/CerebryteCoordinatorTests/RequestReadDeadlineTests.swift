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

// The control API listener's bound on a connection's idle time, its deadline for reading a request whole, and the
// connection closed when a request is answered before it has all arrived (docs/operations.md, "Connection limits").

/// A request whose body never arrives whole: `PUT /roster`, answered outside a session, reads its body before it
/// answers.
private let unfinishedPublication =
  "PUT /roster HTTP/1.1\r\nHost: localhost\r\nContent-Type: \(signedObjectMediaType)\r\nContent-Length: 100000\r\n\r\n"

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

private func settings(
  requestReadSeconds: Int64, idleSeconds: Int64 = ConnectionSettings().idleSeconds,
  maximum: Int64 = ConnectionSettings().maximum
) -> ConnectionSettings {
  var settings = ConnectionSettings()
  settings.requestReadSeconds = requestReadSeconds
  settings.idleSeconds = idleSeconds
  settings.maximum = maximum
  return settings
}

/// Whether `received` is the listener's 408, saying it closes the connection.
private func isTimedOut(_ received: [UInt8]) -> Bool {
  let text = String(decoding: received, as: UTF8.self).lowercased()
  return text.hasPrefix("http/1.1 408 ") && text.contains("\r\nconnection: close\r\n")
}

/// The body of the one answer `received` holds, when it has all of it as its `Content-Length` says.
private func wholeBody(of received: [UInt8]) -> [UInt8]? {
  let text = String(decoding: received, as: UTF8.self)
  guard let end = text.range(of: "\r\n\r\n"),
    let length = text[..<end.lowerBound].lowercased().firstMatch(of: /\r\ncontent-length: (\d+)/)
      .flatMap({ Int($0.1) })
  else { return nil }
  let body = Array(text[end.upperBound...].utf8)
  return body.count == length ? body : nil
}

/// The `listener_read_deadline` lines `log` holds, each a warning.
private func deadlineLines(_ log: CapturedLog) -> [Logger.Metadata] {
  log.all.filter { $0.1 == "listener_read_deadline" }.map { level, _, metadata in
    #expect(level == .warning)
    return metadata
  }
}

/// A request sent a byte at a time keeps restarting the idle timeout, but not the read deadline: once the deadline has
/// passed since its first byte, it is answered 408 and its connection closed. Each closing is counted; one is logged
/// per window, with those not logged since the last.
@Test(.timeLimit(.minutes(1))) func aRequestBodyTrickledPastTheReadDeadlineIsClosed() async throws {
  let coordinator = try Coordinator()
  let metrics = coordinator.queue.metrics
  let log = CapturedLog()
  try await servingAPI(coordinator, settings(requestReadSeconds: 1), log: log) { port in
    // The deadline runs from when the listener reads the head, after it was sent.
    var sent = ContinuousClock.now
    let received = try await trickle([
      startedRequest(unfinishedPublication, to: port), startedRequest(unfinishedPublication, to: port),
    ])
    #expect(ContinuousClock.now - sent >= .seconds(1))
    #expect(received.allSatisfy(isTimedOut), "\(received.map { String(decoding: $0, as: UTF8.self) })")
    #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == 2)
    #expect(deadlineLines(log) == [["listener": "api", "request_read_seconds": "1", "suppressed": "0"]])

    coordinator.fleet.clock.advance(by: Double(RequestReadDeadline.logWindowSeconds))
    sent = ContinuousClock.now
    #expect(try await trickle([startedRequest(unfinishedPublication, to: port)]).allSatisfy(isTimedOut))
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
    for _ in 1...15 { slow.append(try await startedRequest(unfinishedPublication, to: port)) }
    try await eventually { metrics.value(MetricCatalog.listenerConnections, api) == 16 }

    let waiting = WaitingRequest(to: port)
    let trickling = Task { [slow] in try await trickle(slow) }
    #expect(try await waiting.status() == .ok)
    #expect(try await value(of: trickling).allSatisfy(isTimedOut))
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
    #expect(answer.ending == .closed)
    let text = String(decoding: answer.bytes, as: UTF8.self)
    #expect(text.hasPrefix("HTTP/1.1 \(status) "), "\(text)")
    #expect(text.lowercased().contains("\r\nconnection: close\r\n"), "\(text)")
  }
  #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
}

/// A client that keeps sending a body refused as too large gets the whole answer, then the close: the listener shuts
/// its write side and throws the rest away, rather than closing with the body unread, which would reset the
/// connection and could lose the answer.
@Test(.timeLimit(.minutes(1)))
func aRefusedBodyStillBeingSentGetsItsWholeAnswerThenAnOrderlyClose() async throws {
  let coordinator = try Coordinator()
  let length = 4 << 20
  try await servingAPI(coordinator, settings(requestReadSeconds: 30)) { port in
    let connection = try await startedRequest(
      "PUT /roster HTTP/1.1\r\nHost: localhost\r\nContent-Type: \(signedObjectMediaType)\r\nContent-Length: \(length)\r\n\r\n",
      to: port)
    let answer = try await connection.sendWhileReceiving([UInt8](repeating: 0x61, count: length))
    #expect(answer.ending == .closed)
    let text = String(decoding: answer.bytes, as: UTF8.self)
    #expect(text.hasPrefix("HTTP/1.1 413 "), "\(text)")
    #expect(text.lowercased().contains("\r\nconnection: close\r\n"), "\(text)")
    #expect(wholeBody(of: answer.bytes).map { !$0.isEmpty } == true, "\(text)")
  }
}

/// A head trickled a line at a time never gives the listener a part, so only the read deadline, counted from its
/// first byte, ends it: with a 408, well before the idle timeout.
@Test(.timeLimit(.minutes(1))) func aHeadTrickledPastTheReadDeadlineIsClosed() async throws {
  let coordinator = try Coordinator()
  try await servingAPI(coordinator, settings(requestReadSeconds: 1, idleSeconds: 60)) { port in
    let sent = ContinuousClock.now
    let received = try await trickle(
      [startedRequest("GET /health HTTP/1.1\r\nHost: localhost\r\n", to: port)], sending: "X-a: b\r\n")
    #expect(ContinuousClock.now - sent >= .seconds(1))
    #expect(received.allSatisfy(isTimedOut), "\(received.map { String(decoding: $0, as: UTF8.self) })")
  }
  #expect(coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == 1)
}

/// A connection that sends nothing is closed by the idle bound, not held for the server's own 60 s.
@Test(.timeLimit(.minutes(1))) func aSilentConnectionIsClosedByTheIdleBound() async throws {
  let coordinator = try Coordinator()
  try await servingAPI(coordinator, settings(requestReadSeconds: 60, idleSeconds: 1)) { port in
    let opened = ContinuousClock.now
    let connection = try RawConnection(port: port)
    let silence = try await connection.receive(within: testWaitLimit) { _ in false }
    #expect(silence.ending == .closed)
    #expect(silence.bytes.isEmpty)
    #expect(ContinuousClock.now - opened >= .seconds(1))
  }
  #expect(coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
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
    #expect(health.ending == .open)
  }
}

/// A large body that arrives within the deadline, over many reads, is served, and its connection stays open: a job
/// submitted in a session, whose frame is the largest body a client sends.
@Test(.timeLimit(.minutes(1))) func aLargeBodyWithinTheReadDeadlineIsServed() async throws {
  let scene = try await ServedScene()
  let spec = try scene.fleet.jobSpec(payload: Data(repeating: 0x61, count: 600 << 10))
  #expect((512 << 10..<1 << 20).contains(spec.count))
  let key = scene.fleet.key(SessionScene.coordinatorID)
  let app = try scene.coordinator.application(
    .init(port: 0), connectionSettings: settings(requestReadSeconds: 10), responderKey: { _ in key })
  try await app.test(.live) { client in
    let session = try await client.openSession(try scene.initiator())
    #expect(try await client.send(signed("POST", "/jobs", spec), in: session)?.status == 201)
    #expect(try await client.execute(uri: "/health", method: .get).status == .ok)
  }
  #expect(scene.coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
}

/// A claim's request has all arrived before it waits for work, so the read deadline does not cut off the wait for
/// its answer.
@Test(.timeLimit(.minutes(1))) func aLongPollWaitingForItsAnswerOutlastsTheReadDeadline() async throws {
  let scene = try await ServedScene(sleeper: ContinuousClock())
  let fleet = scene.fleet
  let initiator = try scene.initiator(as: Fleet.mac)
  let heartbeat = signed("POST", "/nodes/heartbeat", try fleet.heartbeat(rosterVersion: 2))
  let claim = signed("POST", "/attempts/claim", try fleet.claim(waitSeconds: 3))
  let key = fleet.key(SessionScene.coordinatorID)
  let app = try scene.coordinator.application(
    .init(port: 0), connectionSettings: settings(requestReadSeconds: 1), responderKey: { _ in key })
  try await app.test(.live) { client in
    let session = try await client.openSession(initiator)
    #expect(try await client.send(heartbeat, in: session)?.status == 200)
    let started = ContinuousClock.now
    #expect(try await client.send(claim, in: session)?.status == 204)
    #expect(ContinuousClock.now - started >= .seconds(3))
  }
  #expect(scene.coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
}

// MARK: - Raw connections

/// A connection to the listener on `port` that has sent `request` whole.
private func startedRequest(_ request: String, to port: Int) async throws -> RawConnection {
  let connection = try RawConnection(port: port)
  #expect(try await connection.write(request))
  return connection
}

/// Sends `piece` on each of `connections` every 100 ms until the listener has closed them all, and returns what each
/// received. Each is looked at once more after the bound, so a stall past it is not taken for a connection left open.
private func trickle(_ connections: [RawConnection], sending piece: String = " ") async throws -> [[UInt8]] {
  let started = ContinuousClock.now
  var received = [[UInt8]](repeating: [], count: connections.count)
  var open = Array(connections.indices)
  while true {
    var stillOpen: [Int] = []
    for index in open {
      let read = connections[index].drain()
      received[index] += read.bytes
      guard read.ending == .open, try await connections[index].write(piece) else { continue }
      stillOpen.append(index)
    }
    open = stillOpen
    if open.isEmpty { return received }
    guard ContinuousClock.now - started < testWaitLimit else { throw StillOpen() }
    try await Task.sleep(for: .milliseconds(100))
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

  /// One read of what has arrived, and how the connection stands. Nothing when nothing has arrived and it is open.
  private func readOnce() -> Received {
    var buffer = [UInt8](repeating: 0, count: 16 << 10)
    let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
    if count > 0 { return Received(bytes: Array(buffer.prefix(count)), ending: .open) }
    if count == 0 { return Received(bytes: [], ending: .closed) }
    if errno == EAGAIN || errno == EWOULDBLOCK { return Received(bytes: [], ending: .open) }
    return Received(bytes: [], ending: .reset)
  }

  /// What has arrived so far, and how the connection stands.
  func drain() -> Received {
    var drained = Received(bytes: [], ending: .open)
    while true {
      let read = readOnce()
      drained.bytes += read.bytes
      drained.ending = read.ending
      if read.ending != .open || read.bytes.isEmpty { return drained }
    }
  }

  /// What arrives until `done` holds of it, the listener ends the connection, or `timeout` passes. It reads once more
  /// after the timeout, so a stall past it is not taken for silence.
  func receive(within timeout: Duration, until done: ([UInt8]) -> Bool) async throws -> Received {
    var received = Received(bytes: [], ending: .open)
    let started = ContinuousClock.now
    while true {
      let read = readOnce()
      received.bytes += read.bytes
      received.ending = read.ending
      if read.ending != .open || done(received.bytes) { return received }
      if read.bytes.isEmpty {
        guard ContinuousClock.now - started < timeout else { return received }
        try await Task.sleep(for: .milliseconds(1))
      }
    }
  }

  /// Sends `body` as fast as the listener takes it, as a client that does not read before it has sent would, reading
  /// meanwhile, until the listener ends the connection. What is left of the body once it does is not sent. Fails past
  /// the tests' bound.
  func sendWhileReceiving(_ body: [UInt8]) async throws -> Received {
    var received = Received(bytes: [], ending: .open)
    var sent = 0
    let started = ContinuousClock.now
    while true {
      var moved = false
      if sent < body.count {
        let count = body[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, noSignal) }
        if count > 0 {
          sent += count
          moved = true
        }
      }
      let read = drain()
      received.bytes += read.bytes
      received.ending = read.ending
      if read.ending != .open { return received }
      if !moved && read.bytes.isEmpty {
        guard ContinuousClock.now - started < testWaitLimit else { throw StillOpen() }
        try await Task.sleep(for: .milliseconds(1))
      }
    }
  }
}

/// What a connection received, and how it stands: open, closed by the listener in order, or reset.
private struct Received {
  enum Ending: Equatable { case open, closed, reset }

  var bytes: [UInt8]
  var ending: Ending
}
