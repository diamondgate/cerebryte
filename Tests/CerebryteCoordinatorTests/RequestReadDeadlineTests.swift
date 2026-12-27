import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteScrape

// The control API listener's bound on a connection's idle time, its deadline for reading a request whole, its bound on
// answers that stall, and the connection closed when a request is answered before it has all arrived
// (docs/operations.md, "Connection limits").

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
  writeStallSeconds: Int64 = ConnectionSettings().writeStallSeconds,
  writeMinBytesPerSecond: Int64 = ConnectionSettings().writeMinBytesPerSecond,
  maximum: Int64 = ConnectionSettings().maximum
) -> ConnectionSettings {
  var settings = ConnectionSettings()
  settings.requestReadSeconds = requestReadSeconds
  settings.idleSeconds = idleSeconds
  settings.writeStallSeconds = writeStallSeconds
  settings.writeMinBytesPerSecond = writeMinBytesPerSecond
  settings.maximum = maximum
  return settings
}

/// The API listener's bounds on delivering its answers are its settings', each to its own bound.
@Test(.timeLimit(.minutes(1))) func theAPIListenersBoundsAreItsSettings() {
  var settings = ConnectionSettings()
  settings.writeStallSeconds = 7
  settings.writeMinBytesPerSecond = 4_096
  settings.writeWaitMaxSeconds = 600
  let stalls = settings.writeStalls(
    metrics: MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0), clock: ManualClock(0),
    logger: Logger(label: "test"))
  #expect(stalls.listener == .api)
  #expect(
    [stalls.allowanceSeconds, stalls.minimumBytesPerSecond, stalls.maximumWaitSeconds] == [7, 4_096, 600])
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

/// What the listener counted of one connection it answered 408: its closings at the read deadline, and idle.
private struct Lingered {
  let atDeadline: Double?
  let idle: Double?
}

/// Sends a publication whose head is whole only 2 s after its first byte, and which never has its body, to a listener
/// with a 4 s deadline and a 3 s idle bound, then holds the connection until the listener has closed it. The 408 comes
/// at 4 s and the close at 8 s, so an idle bound the 408 started again would run out at 7 s.
///
/// Nil when the answer was not a 408: a stall let the idle bound close the connection first, which shows nothing.
private func lingerAfterA408() async throws -> Lingered? {
  let coordinator = try Coordinator()
  let metrics = coordinator.queue.metrics
  var lingered: Lingered?
  try await servingAPI(coordinator, settings(requestReadSeconds: 4, idleSeconds: 3)) { port in
    let connection = try await startedRequest(String(unfinishedPublication.dropLast()), to: port)
    try await Task.sleep(for: .seconds(2))
    guard try await connection.write("\r\n") else { return }
    let answer = try await connection.receive(within: testWaitLimit) { _ in false }
    guard isTimedOut(answer.bytes) else { return }
    // The listener has only shut its write side: the connection is its own until this side closes, or it closes it.
    try await eventually { metrics.value(MetricCatalog.listenerConnections, api) == 0 }
    withExtendedLifetime(connection) {}
    lingered = Lingered(
      atDeadline: metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api),
      idle: metrics.value(MetricCatalog.listenerIdleClosedTotal, api))
  }
  return lingered
}

/// The API listener runs the read deadline's handler before the idle bound's, so the idle bound hears that a
/// connection is lingering and never sees the 408: the connection is counted once, at the deadline. In the other
/// order it would be closed, and counted, idle too.
@Test(.timeLimit(.minutes(1)))
func theAPIListenerLeavesALingeringConnectionToTheReadDeadline() async throws {
  var lingered: Lingered?
  for _ in 1...5 where lingered == nil { lingered = try await lingerAfterA408() }
  let counted = try #require(lingered, "no 408 in 5 attempts: the idle bound closed first every time")
  #expect(counted.atDeadline == 1)
  #expect(counted.idle == nil)
}

/// A connection that sends nothing is closed by the idle bound, not held for the server's own 60 s. The closing is
/// counted and logged.
@Test(.timeLimit(.minutes(1))) func aSilentConnectionIsClosedByTheIdleBound() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  try await servingAPI(coordinator, settings(requestReadSeconds: 60, idleSeconds: 1), log: log) { port in
    let opened = ContinuousClock.now
    let connection = try RawConnection(port: port)
    let silence = try await connection.receive(within: testWaitLimit) { _ in false }
    #expect(silence.ending == .closed)
    #expect(silence.bytes.isEmpty)
    #expect(ContinuousClock.now - opened >= .seconds(1))
  }
  #expect(coordinator.queue.metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
  #expect(coordinator.queue.metrics.value(MetricCatalog.listenerIdleClosedTotal, api) == 1)
  #expect(
    log.all.filter { $0.1 == "listener_idle" }.map { [$0.0.rawValue: $0.2] } == [
      ["info": ["listener": "api", "connection_idle_seconds": "1", "suppressed": "0"]]
    ])
}

/// A client that sends requests back to back and reads none of the answers always has a request waiting for its
/// answer, so neither the read deadline nor the idle bound closes its connection. Once its answers fall short of the
/// rate past the allowance, the write bounds do, though the client has read nothing. The closing is counted and
/// logged.
@Test(.timeLimit(.minutes(1))) func aClientThatPipelinesAndReadsNothingIsClosedOnceItsAnswersFallShort()
  async throws
{
  let coordinator = try Coordinator()
  let metrics = coordinator.queue.metrics
  let log = CapturedLog()
  try await servingAPI(
    coordinator,
    settings(requestReadSeconds: 3, idleSeconds: 2, writeStallSeconds: 1, writeMinBytesPerSecond: 1 << 20),
    log: log
  ) { port in
    let connection = try RawConnection(port: port, receiveBufferBytes: 4 << 10)
    let requests = String(repeating: "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n", count: 100_000)
    _ = try await connection.sendWhileTaken(requests, untilStalledFor: .milliseconds(500))
    try await eventually(timeout: .seconds(10)) { metrics.value(MetricCatalog.listenerConnections, api) == 0 }
    #expect(metrics.value(MetricCatalog.listenerWriteStallClosedTotal, api) == 1)
  }
  #expect(metrics.value(MetricCatalog.listenerReadDeadlineClosedTotal, api) == nil)
  #expect(
    log.all.filter { $0.1 == "listener_write_stall" }.map { [$0.0.rawValue: $0.2] } == [
      [
        "warning": [
          "listener": "api", "write_stall_seconds": "1", "write_min_bytes_per_second": "1048576",
          "suppressed": "0",
        ]
      ]
    ])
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
