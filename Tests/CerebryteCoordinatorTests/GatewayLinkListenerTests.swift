import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteScrape
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import Synchronization
import Testing

@testable import CerebryteCoordinator

// The gateway link on the control API listener, dialed as a gateway dials it (docs/spec/link.md, "Transport"): the
// upgrade, the bounds before it, the sign-in, and a roster published through the API closing a link.

/// What dialing the link came to: the link, with the subprotocol its `101` named, or the status it was answered.
enum Dialed: Sendable {
  case link(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>, subprotocol: String?)
  case notUpgraded
}

/// Dials the gateway link on `port` as a gateway does, offering the link's subprotocol.
func dial(_ port: Int) async throws -> Dialed {
  let upgrade = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connect(
    host: "127.0.0.1", port: port
  ) { channel in
    channel.eventLoop.makeCompletedFuture {
      let upgrader = NIOTypedWebSocketClientUpgrader<Dialed>(
        maxFrameSize: LinkMessage.maximumCount + 1, enableAutomaticErrorHandling: false,
        upgradePipelineHandler: { channel, head in
          channel.eventLoop.makeCompletedFuture {
            .link(
              try NIOAsyncChannel(wrappingChannelSynchronously: channel),
              subprotocol: head.headers.first(name: "sec-websocket-protocol"))
          }
        })
      let head = HTTPRequestHead(
        version: .http1_1, method: .GET, uri: Link.gatewayPath,
        headers: HTTPHeaders([
          ("Host", "localhost"), ("Sec-WebSocket-Protocol", Link.subprotocol), ("Content-Length", "0"),
        ]))
      return try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(
        configuration: .init(
          upgradeConfiguration: .init(
            upgradeRequestHead: head, upgraders: [upgrader],
            notUpgradingCompletionHandler: { $0.eventLoop.makeSucceededFuture(.notUpgraded) })))
    }
  }
  return try await upgrade.get()
}

/// The gateway's side of a dialed link.
struct GatewaySide {
  var inbound: NIOAsyncChannelInboundStream<WebSocketFrame>.AsyncIterator
  let outbound: NIOAsyncChannelOutboundWriter<WebSocketFrame>

  /// Sends `bytes` as one binary message, masked.
  func send(_ bytes: Data) async throws {
    try await outbound.write(
      WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(), data: ByteBuffer(bytes: bytes)))
  }

  func send(_ message: LinkMessage) async throws { try await send(try message.encoded()) }

  /// The next link message, or nil once the link closes.
  mutating func next() async throws -> LinkMessage? {
    guard let frame = try await inbound.next(), frame.opcode == .binary else { return nil }
    return try LinkMessage(decoding: Data(frame.data.readableBytesView), sentBy: .listener)
  }

  /// The code the coordinator closed the link with, skipping any message before it.
  mutating func closeCode() async throws -> UInt16? {
    while let frame = try await inbound.next() {
      guard frame.opcode == .connectionClose else { continue }
      var data = frame.data
      return data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
    }
    return nil
  }
}

private struct NotUpgraded: Error {}

/// Runs `body` on the gateway's side of a link dialed on `port`, which must upgrade naming the subprotocol.
@discardableResult
private func onLink<T: Sendable>(
  _ port: Int, _ body: (inout GatewaySide) async throws -> T
) async throws -> T {
  guard case .link(let link, let subprotocol) = try await dial(port) else { throw NotUpgraded() }
  #expect(subprotocol == Link.subprotocol)
  return try await link.executeThenClose { inbound, outbound in
    var side = GatewaySide(inbound: inbound.makeAsyncIterator(), outbound: outbound)
    return try await body(&side)
  }
}

/// A coordinator whose roster binds the gateway to `model-gateway`, served as `serve` serves it.
private struct LinkListenerScene {
  let coordinator: Coordinator
  let log = CapturedLog()

  /// Publishes the genesis roster, then its successor binding the gateway, as the API would.
  init() async throws {
    coordinator = try Coordinator(published: false)
    let fleet = coordinator.fleet
    _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
    let serving = try fleet.successor(of: fleet.roster) { document in
      document.roles.append(
        RosterRole(
          name: "model-gateway", builtin: true,
          grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
      for index in document.identities.indices where document.identities[index].id == Fleet.linux {
        document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
      }
    }
    _ = try await coordinator.queue.publishRoster(serving.encoded)
  }

  func serving(
    connections: ConnectionSettings = ConnectionSettings(), link: LinkSettings = LinkSettings(),
    _ body: (_ port: Int) async throws -> Void
  ) async throws {
    let listening = Mutex<Int?>(nil)
    let application = try coordinator.application(
      .init(port: 0), log: log, connectionSettings: connections, linkSettings: link,
      onServerRunning: { channel in listening.withLock { $0 = channel.localAddress?.port } })
    try await CerebryteCoordinatorTests.serving(application, listening: listening, body)
  }

  func signIn() throws -> Data {
    try coordinator.fleet.sign(
      .gatewaySignIn, body: Data(#"{"service":"model"}"#.utf8), by: Fleet.linux,
      lifetime: GatewaySignIn.maximumLifetime, audience: GatewaySignIn.audience)
  }
}

private let passed = LinkMessage.signInAnswer(LinkReply(status: 200, body: Data()))

/// A gateway dials the link, signs in and holds it; a ping it asks is echoed. The HTTP bounds do not reach it once
/// upgraded: it outlives the idle bound and the read deadline.
@Test(.timeLimit(.minutes(1))) func aGatewaySignsInOnItsLink() async throws {
  let scene = try await LinkListenerScene()
  var connections = ConnectionSettings()
  connections.idleSeconds = 1
  connections.requestReadSeconds = 1
  try await scene.serving(connections: connections) { port in
    try await onLink(port) { side in
      try await side.send(.signIn(try scene.signIn()))
      #expect(try await side.next() == passed)
      try await Task.sleep(for: .milliseconds(2_500))
      try await side.send(.ping(requestID: 1, .ask))
      #expect(try await side.next() == .ping(requestID: 1, .echo))
      let metrics = scene.coordinator.queue.metrics
      #expect(metrics.value(MetricCatalog.gatewayLinks) == 1)
      #expect(metrics.value(MetricCatalog.gatewayLinkSignInsTotal, ["result": "accepted"]) == 1)
    }
  }
}

/// Raised once, and read from anywhere.
private final class Signal: Sendable {
  private let raised = Mutex(false)
  var isRaised: Bool { raised.withLock { $0 } }
  func raise() { raised.withLock { $0 = true } }
}

/// The coordinator stopping closes the links it holds with `1000`.
@Test(.timeLimit(.minutes(1))) func theCoordinatorStoppingClosesItsLinks() async throws {
  let scene = try await LinkListenerScene()
  let object = try scene.signIn()
  let signedIn = Signal()
  let closed = Mutex<Task<UInt16?, any Error>?>(nil)
  try await scene.serving { port in
    let gateway = Task {
      try await onLink(port) { side in
        try await side.send(.signIn(object))
        #expect(try await side.next() == passed)
        signedIn.raise()
        return try await side.closeCode()
      }
    }
    closed.withLock { $0 = gateway }
    try await eventually { signedIn.isRaised }
  }
  #expect(try await value(of: try #require(closed.withLock { $0 })) == 1000)
}

/// A roster published through the API that no longer lets the gateway serve closes its link with `1008`.
@Test(.timeLimit(.minutes(1))) func aPublishedRosterClosesTheLinkOfAGatewayItStopsServing() async throws {
  let scene = try await LinkListenerScene()
  try await scene.serving { port in
    try await onLink(port) { side in
      try await side.send(.signIn(try scene.signIn()))
      #expect(try await side.next() == passed)
      let fleet = scene.coordinator.fleet
      let held = try #require(scene.coordinator.roster.current?.roster)
      let withdrawn = try fleet.successor(of: held) { document in
        for index in document.identities.indices where document.identities[index].id == Fleet.linux {
          document.identities[index].bindings = []
        }
      }
      let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
      client.connect()
      let published = try await client.put(
        "/roster", headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: withdrawn.encoded))
      #expect(published.status == .ok)
      try await client.shutdown()
      #expect(try await side.closeCode() == 1008)
    }
    try await eventually { scene.coordinator.queue.metrics.value(MetricCatalog.gatewayLinks) == 0 }
  }
}

/// A link that has not signed in within `link_sign_in_seconds` is closed with `1008`.
@Test(.timeLimit(.minutes(1))) func aLinkIsClosedForItsSignInDeadline() async throws {
  let scene = try await LinkListenerScene()
  var link = LinkSettings()
  link.signInSeconds = 1
  try await scene.serving(link: link) { port in
    let started = ContinuousClock.now
    try await onLink(port) { side throws in #expect(try await side.closeCode() == 1008) }
    #expect(ContinuousClock.now - started >= .seconds(1))
    #expect(
      scene.coordinator.queue.metrics.value(MetricCatalog.gatewayLinkClosesTotal, ["code": "1008"]) == 1)
  }
}

/// A signed-in link that sends a message over the largest is closed with `1009`, refused by its length. The sign-in
/// is signed before the link is dialed and checked under the default deadline, so a slow machine cannot lapse it.
@Test(.timeLimit(.minutes(1))) func aLinkIsClosedForAnOversizedMessage() async throws {
  let scene = try await LinkListenerScene()
  let signIn = try scene.signIn()
  try await scene.serving { port in
    try await onLink(port) { side in
      try await side.send(.signIn(signIn))
      #expect(try await side.next() == passed)
      try await side.send(Data(count: LinkMessage.maximumCount + 1))
      #expect(try await side.closeCode() == 1009)
    }
    let metrics = scene.coordinator.queue.metrics
    #expect(metrics.value(MetricCatalog.gatewayLinkClosesTotal, ["code": "1009"]) == 1)
    #expect(metrics.value(MetricCatalog.gatewayLinkClosesTotal, ["code": "1008"]) == nil)
  }
}

/// The upgrade head, without its WebSocket headers' end.
private func upgradeHead(
  method: String = "GET", path: String = Link.gatewayPath, version: String = "13",
  subprotocol: String? = Link.subprotocol, key: String? = "dGhlIHNhbXBsZSBub25jZQ==", upgrade: Bool = true
) -> String {
  var head = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\n"
  if upgrade { head += "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: \(version)\r\n" }
  if let key { head += "Sec-WebSocket-Key: \(key)\r\n" }
  if let subprotocol { head += "Sec-WebSocket-Protocol: \(subprotocol)\r\n" }
  return head
}

/// What `request` is answered on a connection of its own, once whole.
private func answer(to request: String, on port: Int) async throws -> String {
  let connection = try RawConnection(port: port)
  #expect(try await connection.write(request))
  let received = try await connection.receive(within: testWaitLimit) { bytes in
    let text = String(decoding: bytes, as: UTF8.self)
    guard let end = text.range(of: "\r\n\r\n"),
      let length = text[..<end.lowerBound].lowercased().firstMatch(of: /\r\ncontent-length: (\d+)/)
        .flatMap({ Int($0.1) })
    else { return false }
    return text[end.upperBound...].utf8.count >= length
  }
  return String(decoding: received.bytes, as: UTF8.self)
}

/// The status line and body of an answer, without the headers that differ between answers, such as its date.
private func statusAndBody(_ answer: String) -> (status: Substring, body: Substring)? {
  guard let line = answer.firstIndex(of: "\r\n"), let end = answer.range(of: "\r\n\r\n") else { return nil }
  return (answer[..<line], answer[end.upperBound...])
}

/// Every request for `/gateway/link` that is not its upgrade, and every upgrade that fails, is answered as a path the
/// API has no operation for is: `404 not_found`, no other reason. So is the upgrade asked a second time on a
/// connection that has served a request already.
@Test(.timeLimit(.minutes(1))) func aRequestThatIsNotTheLinksUpgradeIsNotFound() async throws {
  let scene = try await LinkListenerScene()
  try await scene.serving { port in
    let unknownPath = "GET /no-such-path HTTP/1.1\r\nHost: localhost\r\n\r\n"
    let notFound = try #require(statusAndBody(try await answer(to: unknownPath, on: port)))
    #expect(notFound.status == "HTTP/1.1 404 Not Found")
    let requests = [
      upgradeHead(subprotocol: nil), upgradeHead(subprotocol: "cerebryte-link.v2"),
      upgradeHead(method: "POST"), upgradeHead(path: Link.gatewayPath + "/"),
      upgradeHead(path: Link.gatewayPath + "?a=1"), upgradeHead(version: "12"), upgradeHead(key: nil),
      upgradeHead(upgrade: false), upgradeHead() + "Content-Length: 2\r\n\r\n{}",
      upgradeHead() + "Sec-WebSocket-Version: 13\r\n",
    ]
    for request in requests {
      let answer = try #require(statusAndBody(try await answer(to: request + "\r\n", on: port)))
      #expect(answer.status == notFound.status, "\(request)")
      #expect(answer.body == notFound.body, "\(request)")
    }
    let second = try RawConnection(port: port)
    let health = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n"
    #expect(try await second.write(health + upgradeHead() + "\r\n"))
    let both = try await second.receive(within: testWaitLimit) { bytes in
      String(decoding: bytes, as: UTF8.self).contains("404 Not Found")
    }
    let statuses = String(decoding: both.bytes, as: UTF8.self).matches(of: /HTTP\/1\.1 (\d{3})/)
      .map { String($0.1) }
    #expect(statuses == ["200", "404"])
  }
}

/// An upgrade head trickled past the read deadline is answered 408 and its connection closed, never upgraded, though
/// each byte restarts the idle bound.
@Test(.timeLimit(.minutes(1))) func anUpgradeTrickledPastTheReadDeadlineIsClosed() async throws {
  let scene = try await LinkListenerScene()
  var connections = ConnectionSettings()
  connections.requestReadSeconds = 1
  connections.idleSeconds = 1
  try await scene.serving(connections: connections) { port in
    let connection = try RawConnection(port: port)
    var received: [UInt8] = []
    let started = ContinuousClock.now
    for piece in upgradeHead().map(String.init) {
      let read = connection.drain()
      received += read.bytes
      guard read.ending == .open, try await connection.write(piece) else { break }
      guard ContinuousClock.now - started < testWaitLimit else { throw StillOpen() }
      try await Task.sleep(for: .milliseconds(100))
    }
    received += try await connection.receive(within: testWaitLimit) { _ in false }.bytes
    let text = String(decoding: received, as: UTF8.self).lowercased()
    #expect(text.hasPrefix("http/1.1 408 "), "\(text)")
    #expect(text.contains("\r\nconnection: close\r\n"))
    #expect(ContinuousClock.now - started >= .seconds(1))
    #expect(
      scene.coordinator.queue.metrics.value(
        MetricCatalog.listenerReadDeadlineClosedTotal, ["listener": "api"]) == 1)
  }
}

/// A first request whose head does not parse is answered 400, saying the connection closes, and never upgraded.
@Test(.timeLimit(.minutes(1))) func aFirstHeadThatDoesNotParseIsAnsweredBadRequest() async throws {
  let scene = try await LinkListenerScene()
  try await scene.serving { port in
    let connection = try RawConnection(port: port)
    #expect(try await connection.write("GET /gateway/link HTTP/1.1\r\nHost localhost\r\n\r\n"))
    let received = try await connection.receive(within: testWaitLimit) { _ in false }
    let text = String(decoding: received.bytes, as: UTF8.self).lowercased()
    #expect(text.hasPrefix("http/1.1 400 "), "\(text)")
    #expect(text.contains("\r\nconnection: close\r\n"))
    #expect(received.ending != .open)
  }
}

/// `payload` as one WebSocket frame of `opcode` from the gateway, masked.
private func maskedFrame(_ opcode: UInt8, _ payload: [UInt8]) -> [UInt8] {
  let key: [UInt8] = [0x12, 0x34, 0x56, 0x78]
  let masked: UInt8 = 0x80
  let count = UInt64(payload.count)
  var frame: [UInt8] = [0x80 | opcode]
  // The length in the second byte, or 126 or 127 there and the length in the next 2 or 8 bytes.
  let lengthBytes = count < 126 ? 0 : count < 65_536 ? 2 : 8
  frame.append(masked | UInt8(lengthBytes == 0 ? count : lengthBytes == 2 ? 126 : 127))
  for index in (0..<lengthBytes).reversed() { frame.append(UInt8((count >> UInt64(index * 8)) & 0xFF)) }
  frame += key
  for (offset, byte) in payload.enumerated() { frame.append(byte ^ key[offset % 4]) }
  return frame
}

/// A gateway that sends pings and reads nothing cannot make the coordinator queue answers: before its sign-in passes
/// none is sent, and once it has, the link reads no more of the connection while its writes back up.
@Test(.timeLimit(.minutes(1))) func aGatewayThatReadsNothingCannotMakeTheLinkQueue() async throws {
  let scene = try await LinkListenerScene()
  try await scene.serving { port in
    let connection = try RawConnection(port: port, receiveBufferBytes: 4096)
    #expect(try await connection.write(upgradeHead() + "\r\n"))
    let upgraded = try await connection.receive(within: testWaitLimit) {
      String(decoding: $0, as: UTF8.self).contains("\r\n\r\n")
    }
    #expect(String(decoding: upgraded.bytes, as: UTF8.self).hasPrefix("HTTP/1.1 101 "))
    let ping = maskedFrame(0x9, [UInt8](repeating: 7, count: 125))
    let before = Array([[UInt8]](repeating: ping, count: 4_096).joined())
    #expect(try await connection.sendWhileTaken(before, untilStalledFor: .seconds(2)) == before.count)
    #expect(try await connection.receive(within: .milliseconds(200)) { !$0.isEmpty }.bytes.isEmpty)

    let signIn = Array(try LinkMessage.signIn(try scene.signIn()).encoded())
    #expect(try await connection.write(maskedFrame(0x2, signIn)))
    let answer = Array(try passed.encoded())
    let answered = try await connection.receive(within: testWaitLimit) { $0.count >= 2 + answer.count }
    #expect(answered.bytes == [0x82, UInt8(answer.count)] + answer)

    let after = Array([[UInt8]](repeating: ping, count: 256 << 10).joined())
    let sent = try await connection.sendWhileTaken(after, untilStalledFor: .seconds(1))
    #expect(sent < after.count, "the link read \(sent) bytes of pings it could not answer")
    let queued = scene.coordinator.queue.metrics.value(MetricCatalog.linkQueuedBytes) ?? 0
    #expect(queued <= Double(1 << 20), "\(queued) bytes queued")
  }
}
