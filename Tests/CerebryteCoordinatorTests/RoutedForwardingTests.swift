import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Logging
import NIOCore
import NIOWebSocket
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// Routed sessions end to end (docs/spec/session.md, "Routed sessions"; docs/spec/link.md): an initiator's hello and
// frames to the coordinator's API, forwarded over the gateway link to a gateway that signed in with its own software
// key and answers them from a session table of its own, as a model gateway does.

/// The gateways the scene's roster serves through, each a node bound to `model-gateway`.
private let gateway = Fleet.linux
private let otherGateway = Fleet.mac

/// A coordinator enrolled as ``SessionScene/coordinatorID``, whose roster binds ``gateway`` and ``otherGateway`` to
/// `model-gateway`, served on a port of its own.
private struct RoutedScene {
  let served: ServedScene
  let log = CapturedLog()

  init() async throws {
    served = try await ServedScene()
    let serving = try served.successor { document in
      document.roles.append(
        RosterRole(
          name: "model-gateway", builtin: true,
          grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
      for index in document.identities.indices
      where [gateway, otherGateway].contains(document.identities[index].id) {
        document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
      }
    }
    _ = try await served.coordinator.queue.publishRoster(serving)
  }

  var fleet: Fleet { served.fleet }
  var metrics: MetricRegistry { served.coordinator.queue.metrics }

  func serving(
    sessions: SessionSettings = SessionSettings(), link: LinkSettings = LinkSettings(),
    interleaving: SessionService.Interleaving = SessionService.Interleaving(),
    _ body: (_ port: Int) async throws -> Void
  ) async throws {
    let listening = Mutex<Int?>(nil)
    let key = fleet.key(SessionScene.coordinatorID)
    let application = try served.coordinator.application(
      .init(port: 0), log: log, sessionSettings: sessions, linkSettings: link, responderKey: { _ in key },
      onServerRunning: { channel in listening.withLock { $0 = channel.localAddress?.port } },
      sessionInterleaving: interleaving)
    try await CerebryteCoordinatorTests.serving(application, listening: listening, body)
  }

  /// A handshake by `id` toward ``gateway`` for the model service.
  func initiator(as id: String = Fleet.laptop) throws -> SessionInitiator {
    try served.initiator(as: id, to: gateway, for: .model)
  }

  func frames(_ result: RoutedFrameResult) -> Double? {
    metrics.value(MetricCatalog.routedFramesTotal, ["result": result.rawValue])
  }
}

/// A client of the API on `port`, shut down once `body` is done.
private func client<T>(_ port: Int, _ body: (TestClient) async throws -> T) async throws -> T {
  let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
  client.connect()
  do {
    let value = try await body(client)
    try await client.shutdown()
    return value
  } catch {
    try? await client.shutdown()
    throw error
  }
}

extension TestClient {
  fileprivate func frame(_ frame: Data) async throws -> Response {
    try await post(
      "/sessions/frames", headers: [.contentType: sessionFrameMediaType], body: ByteBuffer(bytes: frame))
  }

  fileprivate func hello(_ hello: Data) async throws -> Response {
    try await post(
      "/sessions", headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: hello))
  }

  fileprivate func publish(_ uri: String, _ object: Data) async throws -> Response {
    try await put(uri, headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: object))
  }

  /// A whole handshake through the API.
  fileprivate func openSession(_ handshake: SessionInitiator) async throws -> InitiatorSession {
    let accepted = try await hello(handshake.hello)
    guard accepted.status == .ok else { throw SessionSceneError.unexpected("hello: \(accepted.status)") }
    let (session, finish) = try handshake.accept(accepted.bytes)
    let finished = try await frame(finish)
    guard finished.status == .noContent else {
      throw SessionSceneError.unexpected("finish: \(finished.status)")
    }
    return session
  }

  /// One request through `session`: the response, or nil when the session was closed instead.
  fileprivate func send(_ request: SessionRequest, in session: InitiatorSession) async throws
    -> SessionResponse?
  {
    try await response(to: try frame(try session.seal(request)), in: session)
  }
}

extension TestClient.Response {
  fileprivate var bytes: Data { body.map { Data(buffer: $0) } ?? Data() }
  fileprivate var problem: Problem? { try? JSONDecoder().decode(Problem.self, from: bytes) }
}

/// The response `answer` holds, or nil for a close.
private func response(to answer: TestClient.Response, in session: InitiatorSession) throws -> SessionResponse?
{
  guard answer.status == .ok else { throw SessionSceneError.unexpected("frame: \(answer.status)") }
  switch try session.open(answer.bytes) {
  case .response(let response): return response
  case .closed: return nil
  }
}

/// A model gateway's side of its links: it signs in with its own software key, answers each routed hello and frame it
/// is sent from a session table of its own, which outlives any one link, and keeps the `ended`s it is told. Its answers
/// can be held back, to be sent once released, and the next frame's answer can be forged.
private final class FakeGateway: Sendable {
  private struct State {
    var outbound: NIOAsyncChannelOutboundWriter<WebSocketFrame>?
    var signedIn = false
    var holding = false
    var held: [LinkMessage] = []
    var forgeNext: LinkReply?
    var ended: [LinkMessage] = []
    var hellos = 0
    var frames = 0
    var closeCodes: [UInt16?] = []
    var pings: UInt64 = 0
    var echoes: Set<UInt64> = []
  }

  let id: String
  let table: SessionStore
  private let identity: SessionIdentity
  private let scene: RoutedScene
  private let state = Mutex(State())
  private let running = Mutex<Task<Void, any Error>?>(nil)

  init(_ scene: RoutedScene, as id: String = gateway, sessions: SessionSettings = SessionSettings()) {
    self.id = id
    self.scene = scene
    let fleet = scene.fleet
    identity = SessionIdentity(id: id, key: fleet.key(id))
    let queue = scene.served.coordinator.queue
    let logger = Logger(label: "gateway")
    let instruments = sessionInstruments(logger)
    table = SessionStore(
      settings: sessions, clock: fleet.clock, signingClock: fleet.clock,
      roster: { queue.heldRoster },
      replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
      logger: logger, frameFreshness: JobObjects.heartbeatFreshness,
      service: .model)
  }

  var ended: [LinkMessage] { state.withLock { $0.ended } }
  var hellos: Int { state.withLock { $0.hellos } }
  var frames: Int { state.withLock { $0.frames } }
  /// The close code of each link the coordinator closed, nil for none given, in order.
  var closeCodes: [UInt16?] { state.withLock { $0.closeCodes } }

  /// Dials the link on `port` and signs in, returning once the coordinator answered the sign-in with `200`: it closes a
  /// link that sends anything while it checks the sign-in. The link is read until it closes.
  func link(_ port: Int) async throws {
    state.withLock { $0.signedIn = false }
    guard case .link(let link, _) = try await dial(port) else {
      throw SessionSceneError.unexpected("no link")
    }
    let signIn = try scene.fleet.sign(
      .gatewaySignIn, body: Data(#"{"service":"model"}"#.utf8), by: id,
      lifetime: GatewaySignIn.maximumLifetime,
      audience: GatewaySignIn.audience)
    let task = Task {
      try await link.executeThenClose { inbound, outbound in
        self.state.withLock { $0.outbound = outbound }
        defer { self.state.withLock { $0.outbound = nil } }
        try await self.write(.signIn(signIn))
        for try await frame in inbound {
          guard frame.opcode != .connectionClose else {
            var data = frame.data
            let code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
            self.state.withLock { $0.closeCodes.append(code) }
            return
          }
          guard frame.opcode == .binary else { continue }
          try await self.answer(
            try LinkMessage(decoding: Data(frame.data.readableBytesView), sentBy: .listener))
        }
      }
    }
    running.withLock { $0 = task }
    try await eventually { state.withLock { $0.signedIn } }
  }

  /// Closes the link from the gateway's side with `1000`, as a network drop would leave it, and waits for it to end.
  /// The answers held back go with it, as answers never written on a link that dropped.
  func drop() async throws {
    let outbound = state.withLock { $0.outbound }
    var data = ByteBuffer()
    data.write(webSocketErrorCode: .normalClosure)
    try await outbound?.write(
      WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: data))
    try await finished()
    state.withLock { state in
      state.holding = false
      state.held = []
    }
  }

  /// Waits for the link to end.
  func finished() async throws {
    if let task = running.withLock({ $0 }) { try await value(of: task) }
  }

  func hold() { state.withLock { $0.holding = true } }

  /// Sends every answer held back, and holds none from now on.
  func release() async throws {
    let held = state.withLock { state in
      let held = state.held
      state.held = []
      state.holding = false
      return held
    }
    for message in held { try await write(message) }
  }

  /// Asks a ping and waits for its echo: the coordinator has read everything sent before it.
  func roundTrip() async throws {
    let id = state.withLock { state in
      state.pings += 1
      return state.pings
    }
    try await write(.ping(requestID: id, .ask))
    try await eventually { state.withLock { $0.echoes.contains(id) } }
  }

  /// Answers the next frame with `reply`, which its table never sees.
  func forgeNextAnswer(_ reply: LinkReply) { state.withLock { $0.forgeNext = reply } }

  func send(_ message: LinkMessage) async throws { try await write(message) }

  private func write(_ message: LinkMessage) async throws {
    guard let outbound = state.withLock({ $0.outbound }) else { return }
    try await outbound.write(
      WebSocketFrame(
        fin: true, opcode: .binary, maskKey: .random(), data: ByteBuffer(bytes: try message.encoded())))
  }

  private func answer(_ message: LinkMessage) async throws {
    let answer: LinkMessage
    switch message {
    case .hello(let requestID, let origin, let hello):
      answer = .accept(requestID: requestID, reply(opening: hello, from: origin))
    case .frame(let requestID, let frame):
      let forged = state.withLock { state in
        defer { state.forgeNext = nil }
        return state.forgeNext
      }
      answer = .answer(requestID: requestID, forged ?? reply(to: frame))
    case .ended:
      state.withLock { $0.ended.append(message) }
      return
    case .ping(let requestID, .ask):
      return try await write(.ping(requestID: requestID, .echo))
    case .ping(let requestID, .echo):
      state.withLock { _ = $0.echoes.insert(requestID) }
      return
    case .signInAnswer(let reply):
      state.withLock { $0.signedIn = reply.status == 200 }
      return
    default:
      return
    }
    // Counted once its answer is held or about to be written, so a test that waits on the count and then releases
    // finds the answer held.
    let holding = state.withLock { state in
      if case .accept = answer { state.hellos += 1 } else { state.frames += 1 }
      if state.holding { state.held.append(answer) }
      return state.holding
    }
    if !holding { try await write(answer) }
  }

  private func reply(opening hello: Data, from origin: LinkOrigin) -> LinkReply {
    do {
      let accept = try table.open(hello, as: identity, from: origin == .direct ? .direct : .relay)
      return LinkReply(status: 200, body: accept)
    } catch {
      return Self.reply(APIProblem(error))
    }
  }

  private func reply(to frame: Data) -> LinkReply {
    do {
      switch try table.receive(frame, from: .direct) {
      case .opened, .closed: return LinkReply(status: 204, body: Data())
      case .ending(let close): return LinkReply(status: 200, body: close)
      case .request(let request, let exchange):
        let echo = SessionResponse(status: 200, contentType: "text/plain", body: Data(request.path.utf8))
        return LinkReply(
          status: 200, body: try table.respond(echo, to: exchange, fallback: SessionResponse(status: 500)))
      }
    } catch {
      return Self.reply(APIProblem(error))
    }
  }

  /// `problem` as the gateway answers it, the coordinator's status and Problem for the same reason.
  private static func reply(_ problem: APIProblem) -> LinkReply {
    let response = SessionDispatcher.problem(problem)
    return LinkReply(status: UInt16(response.status), body: response.body)
  }
}

/// A frame of `type` and `counter` for session `id`, laid out as a session's, whose ciphertext no context opens.
func junk(_ type: FrameType, _ id: SessionID, counter: UInt32, buckets: Int = 1) -> Data {
  var bytes = Data([0, 1, type.rawValue]) + id.bytes
  withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
  let ciphertext = Data(repeating: 0xA5, count: buckets * SealedBox.bucketCount + SealedBox.tagCount)
  withUnsafeBytes(of: UInt32(ciphertext.count).bigEndian) { bytes.append(contentsOf: $0) }
  return bytes + ciphertext
}

private let echoRequest = SessionRequest(method: "GET", path: "/models")

// MARK: Exchanges

/// A routed session end to end: its hello forwarded and accepted by the gateway, its finish, a request answered by
/// the gateway, and its close. The coordinator counts each frame forwarded and opened, the session among its own and
/// routed ones while it is open, and its handshake.
@Test(.timeLimit(.minutes(1))) func aRoutedSessionIsForwardedToItsGatewayAndAnswered() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let handshake = try scene.initiator()
      let session = try await client.openSession(handshake)
      #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 1)
      #expect(scene.metrics.value(MetricCatalog.sessionsActive) == 1)
      let response = try await client.send(echoRequest, in: session)
      #expect(response == SessionResponse(status: 200, contentType: "text/plain", body: Data("/models".utf8)))
      let close = try #require(session.close())
      #expect(try await client.frame(close).status == .noContent)
      let late = try await client.frame(junk(.request, session.sessionID, counter: 2))
      #expect(late.problem?.reason == "session_unknown")
    }
    #expect(gatewaySide.frames == 3)
    try await gatewaySide.drop()
  }
  #expect(scene.frames(.forwarded) == 3)
  #expect(scene.frames(.opened) == 3)
  #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  #expect(scene.metrics.value(MetricCatalog.handshakesTotal, ["result": "opened"]) == 1)
  #expect(scene.log.closeReasons == ["peer_closed"])
  #expect(gatewaySide.ended.isEmpty)
}

/// A frame refused while another is in flight never reached the gateway, so its initiator sends the same bytes again
/// once the other is answered, and they open. The other here is a forged frame with the session's counter, which the
/// gateway refuses and which moves nothing.
@Test(.timeLimit(.minutes(1))) func aFrameRefusedInFlightIsSentAgainWithTheSameBytes() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      let genuine = try session.seal(echoRequest)
      gatewaySide.hold()
      let forged = Task {
        try await CerebryteCoordinatorTests.client(port) { other in
          try await other.frame(junk(.request, session.sessionID, counter: 1))
        }
      }
      try await eventually { gatewaySide.frames == 2 }
      let refused = try await client.frame(genuine)
      #expect(refused.status == .badRequest)
      #expect(refused.problem?.reason == "frame_refused")
      #expect(scene.frames(.refusedInFlight) == 1)
      try await gatewaySide.release()
      let forgedAnswer = try await value(of: forged)
      #expect(forgedAnswer.status == .badRequest)
      #expect(forgedAnswer.problem?.reason == "frame_refused")
      let answered = try await client.frame(genuine)
      #expect(try response(to: answered, in: session)?.body == Data("/models".utf8))
    }
    try await gatewaySide.drop()
  }
  #expect(gatewaySide.frames == 3)
  #expect(scene.frames(.opened) == 2)
}

/// A session's frames past `routed_frames_per_second` in one second of the coordinator's monotonic clock are refused
/// before they are forwarded, closes included in the count; a flood of them reaches the gateway not once, raises
/// `routed_frames_refused` once, and the same bytes open in the next second.
@Test(.timeLimit(.minutes(1))) func framesPastTheRateAreRefusedAndOpenInTheNextSecond() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  var link = LinkSettings()
  link.routedFramesPerSecond = 4
  link.routedFramesRefusedAlertThreshold = 10
  try await scene.serving(link: link) { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      // The finish and three requests are four frames in this second.
      let session = try await client.openSession(try scene.initiator())
      for _ in 0..<3 { #expect(try await client.send(echoRequest, in: session) != nil) }
      let over = try session.seal(echoRequest)
      for _ in 0..<12 {
        let refused = try await client.frame(over)
        #expect(refused.status == .badRequest)
        #expect(refused.problem?.reason == "frame_refused")
      }
      #expect(gatewaySide.frames == 4)
      #expect(scene.frames(.refusedRate) == 12)
      #expect(scene.log.lines("routed_frames_refused").count == 1)
      scene.fleet.clock.advance(by: 1)
      #expect(try response(to: try await client.frame(over), in: session) != nil)
    }
    try await gatewaySide.drop()
  }
}

/// A session survives its gateway's link dropping: its frames are answered `responder_unavailable`, with `Retry-After`,
/// never forwarded, until the gateway links again, and then the same bytes open.
@Test(.timeLimit(.minutes(1))) func aSessionSurvivesItsLinkDroppingAndOpensOverTheNext() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      try await gatewaySide.drop()
      try await eventually { scene.metrics.value(MetricCatalog.gatewayLinks) == 0 }
      let frame = try session.seal(echoRequest)
      let unavailable = try await client.frame(frame)
      #expect(unavailable.status == .serviceUnavailable)
      #expect(unavailable.problem?.reason == "responder_unavailable")
      #expect(unavailable.headers[.retryAfter] == "5")
      #expect(scene.frames(.refusedUnavailable) == 1)
      let hello = try await client.hello(try scene.initiator().hello)
      #expect(hello.status == .serviceUnavailable)
      #expect(hello.problem?.reason == "responder_unavailable")
      #expect(hello.headers[.retryAfter] == "5")
      try await gatewaySide.link(port)
      #expect(try response(to: try await client.frame(frame), in: session) != nil)
    }
    try await gatewaySide.drop()
  }
  #expect(gatewaySide.hellos == 1)
  #expect(scene.log.closeReasons == ["shutdown"])
}

/// A request whose answer the gateway still holds as its link drops may have opened there, so its session cannot go on:
/// the coordinator ends it as `link_closed`, telling the gateway nothing, and answers the request `session_unknown`.
/// Its initiator opens a new session once the gateway links again, and nothing is left held.
@Test(.timeLimit(.minutes(1))) func aRequestInFlightAsItsLinkDropsEndsItsSessionAndItsInitiatorReopens()
  async throws
{
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      gatewaySide.hold()
      let request = try session.seal(echoRequest)
      let waiting = Task {
        try await CerebryteCoordinatorTests.client(port) { other in try await other.frame(request) }
      }
      try await eventually { gatewaySide.frames == 2 }
      try await gatewaySide.drop()
      let answer = try await value(of: waiting)
      #expect(answer.status == .unauthorized)
      #expect(answer.problem?.reason == "session_unknown")
      #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
      try await gatewaySide.link(port)
      let reopened = try await client.openSession(try scene.initiator())
      #expect(try await client.send(echoRequest, in: reopened) != nil)
      #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 1)
    }
    try await gatewaySide.drop()
  }
  #expect(scene.log.closeReasons.first == "link_closed")
  #expect(scene.frames(.answerLost) == 1)
  #expect(gatewaySide.ended.isEmpty)
}

/// The gateway's `ended` ends the session it names at the coordinator, which tells it nothing back; a frame in flight
/// is answered `session_unknown` at once, and later frames are never forwarded. Another gateway's `ended` for the
/// session, or one for no session held, ends nothing.
@Test(.timeLimit(.minutes(1))) func aGatewaysEndedEndsItsSessionAndAnswersItsWaiterAtOnce() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  let other = FakeGateway(scene, as: otherGateway)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await other.link(port)
    try await client(port) { client in
      let handshake = try scene.initiator()
      let session = try await client.openSession(handshake)
      let id = session.sessionID.bytes
      try await other.send(.ended(requestID: 1, sessionID: id, reason: "idle"))
      try await other.roundTrip()
      try await gatewaySide.send(
        .ended(requestID: 1, sessionID: Data(repeating: 9, count: 16), reason: "idle"))
      try await gatewaySide.roundTrip()
      #expect(try await client.send(echoRequest, in: session) != nil)
      gatewaySide.hold()
      let held = try session.seal(echoRequest)
      let waiting = Task {
        try await CerebryteCoordinatorTests.client(port) { waiter in try await waiter.frame(held) }
      }
      try await eventually { gatewaySide.frames == 3 }
      try await gatewaySide.send(.ended(requestID: 1, sessionID: id, reason: "aged"))
      let answer = try await value(of: waiting)
      #expect(answer.status == .unauthorized)
      #expect(answer.problem?.reason == "session_unknown")
      #expect(try await client.frame(held).problem?.reason == "session_unknown")
      #expect(gatewaySide.frames == 3)
      try await gatewaySide.release()
    }
    try await gatewaySide.drop()
    try await other.drop()
  }
  let closed = scene.log.lines("session_closed")
  #expect(closed.map { $0["reason"]?.description } == ["responder_ended"])
  #expect(closed.first?["responder_reason"]?.description == "aged")
  #expect(gatewaySide.ended.isEmpty)
  #expect(other.ended.isEmpty)
}

/// A roster published through the API that changes the gateway's roster entry, though it still serves, ends its
/// routed sessions, each told to it as `roster_changed`, and keeps its link.
@Test(.timeLimit(.minutes(1))) func aRosterChangeEndsTheRoutedSessionsAndTellsTheGateway() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let handshake = try scene.initiator()
      let session = try await client.openSession(handshake)
      let relabeled = try scene.served.successor { document in
        for index in document.identities.indices where document.identities[index].id == gateway {
          document.identities[index].labels.append("relabeled")
        }
      }
      #expect(try await client.publish("/roster", relabeled).status == .ok)
      try await eventually { !gatewaySide.ended.isEmpty }
      let helloID = try #require(gatewaySide.ended.first?.requestID)
      #expect(
        gatewaySide.ended == [
          .ended(
            requestID: helloID, sessionID: session.sessionID.bytes,
            reason: LinkEndReason.rosterChanged.rawValue)
        ])
      #expect(try await client.frame(try session.seal(echoRequest)).problem?.reason == "session_unknown")
      #expect(scene.metrics.value(MetricCatalog.gatewayLinks) == 1)
    }
    try await gatewaySide.drop()
  }
  #expect(scene.log.closeReasons == ["roster_entry_changed"])
}

/// A reset of the coordinator's clock ends every routed session in its quarantine, each told to its gateway as
/// `clock_reset`, and keeps the link.
@Test(.timeLimit(.minutes(1))) func aClockQuarantineEndsTheRoutedSessionsAndKeepsTheLink() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  let coordinator = scene.served.coordinator
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      // The mark run an hour ahead, then a reset of the coordinator's own that replaces it.
      scene.fleet.clock.advance(by: 3_600)
      _ = coordinator.clockGuard.status
      scene.fleet.clock.advance(by: -3_600)
      let reset = try scene.fleet.clockReset(for: SessionScene.coordinatorID, replaces: Fleet.start + 3_600)
      #expect(
        try await client.publish("/nodes/\(SessionScene.coordinatorID)/clock-reset", reset).status == .ok)
      try await eventually { !gatewaySide.ended.isEmpty }
      #expect(gatewaySide.ended.map(\.endedReason) == [LinkEndReason.clockReset.rawValue])
      #expect(gatewaySide.ended.first.map(\.endedSession) == session.sessionID.bytes)
      #expect(scene.metrics.value(MetricCatalog.gatewayLinks) == 1)
    }
    try await gatewaySide.drop()
  }
  #expect(scene.log.closeReasons == ["clock_reset"])
}

/// The coordinator stopping ends its routed sessions and closes the link with `1000`, telling the gateway of no
/// session's end.
@Test(.timeLimit(.minutes(1))) func theCoordinatorStoppingClosesTheLinkAndTellsNoEnd() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in _ = try await client.openSession(try scene.initiator()) }
  }
  try await gatewaySide.finished()
  #expect(gatewaySide.closeCodes == [1000])
  #expect(gatewaySide.ended.isEmpty)
  #expect(scene.log.closeReasons == ["shutdown"])
}

/// A gateway that restarted holds none of the sessions it answered before: its `session_unknown` for one ends the
/// coordinator's copy at once, so its initiator's place is free for a new session without ending another, and the
/// gateway is told nothing back.
@Test(.timeLimit(.minutes(1))) func aRestartedGatewaysSessionUnknownFreesItsInitiatorsPlace() async throws {
  let scene = try await RoutedScene()
  var sessions = SessionSettings()
  sessions.perIdentity = 2
  let before = FakeGateway(scene)
  let after = FakeGateway(scene)
  try await scene.serving(sessions: sessions) { port in
    try await before.link(port)
    try await client(port) { client in
      let first = try await client.openSession(try scene.initiator())
      _ = try await client.openSession(try scene.initiator())
      try await before.drop()
      try await after.link(port)
      let unknown = try await client.frame(try first.seal(echoRequest))
      #expect(unknown.status == .unauthorized)
      #expect(unknown.problem?.reason == "session_unknown")
      #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 1)
      let third = try await client.openSession(try scene.initiator())
      #expect(try await client.send(echoRequest, in: third) != nil)
      #expect(
        try await client.frame(junk(.request, first.sessionID, counter: 2)).problem?.reason
          == "session_unknown")
      #expect(after.frames == 3)
    }
    try await after.drop()
  }
  let closed = scene.log.lines("session_closed").first
  #expect(closed?["reason"]?.description == "responder_ended")
  #expect(closed?["responder_reason"]?.description == "session_unknown")
  #expect(!scene.log.closeReasons.contains("evicted"))
  #expect(after.ended.isEmpty)
}

/// A gateway that ends a session as a request arrives answers with its close, which ends the coordinator's copy at
/// once and reaches the initiator; the gateway's `ended` after it finds the session ended, and the gateway is told
/// nothing back.
@Test(.timeLimit(.minutes(1))) func aGatewaysCloseEndsTheSessionAtTheCoordinatorAndReachesItsInitiator()
  async throws
{
  let scene = try await RoutedScene()
  var shorter = SessionSettings()
  shorter.idleSeconds = 60
  let gatewaySide = FakeGateway(scene, sessions: shorter)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      scene.fleet.clock.advance(by: 61)
      #expect(try await client.send(echoRequest, in: session) == nil)
      #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
      try await gatewaySide.send(
        .ended(requestID: 1, sessionID: session.sessionID.bytes, reason: LinkEndReason.idle.rawValue))
      try await gatewaySide.roundTrip()
      #expect(
        try await client.frame(junk(.request, session.sessionID, counter: 2)).problem?.reason
          == "session_unknown")
    }
    try await gatewaySide.drop()
  }
  let closed = scene.log.lines("session_closed")
  #expect(closed.map { $0["reason"]?.description } == ["responder_ended"])
  #expect(closed.first?["responder_reason"]?.description == "closed")
  #expect(gatewaySide.ended.isEmpty)
  #expect(gatewaySide.frames == 2)
}

/// Holds the request waiting on a routed answer, while `armed` says so, until the coordinator has ended its session:
/// by the gateway's `ended` sent after that answer, unless the answer ended it first. That fixes the order a loaded
/// coordinator can come to, in which the `ended` is read before the request resumes. It blocks, as an interleaving
/// point cannot suspend, and no longer than ``testWaitLimit``.
private func untilSessionEnded(
  _ scene: RoutedScene, armed: @escaping @Sendable () -> Bool
) -> SessionService.Interleaving {
  SessionService.Interleaving(afterLinkAnswer: {
    guard armed() else { return }
    let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
    while scene.log.closeReasons.isEmpty, ContinuousClock.now < deadline {
      Thread.sleep(forTimeInterval: 0.001)
    }
  })
}

/// A gateway that ends a session as a request of it arrives sends the request's answer, then its `ended`, at once.
/// The answer settles the request as the coordinator reads it, before the `ended`, so the response still reaches the
/// initiator, even when the request waiting on it resumes only after the `ended` was read. The session ends once, as
/// `responder_ended`, and the gateway is told nothing back.
@Test(.timeLimit(.minutes(1))) func anAnswerFollowedAtOnceByItsEndedStillReachesItsInitiator() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  let armed = Mutex(false)
  try await scene.serving(interleaving: untilSessionEnded(scene, armed: { armed.withLock { $0 } })) { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      gatewaySide.hold()
      armed.withLock { $0 = true }
      let request = try session.seal(echoRequest)
      let waiting = Task {
        try await CerebryteCoordinatorTests.client(port) { other in try await other.frame(request) }
      }
      try await eventually { gatewaySide.frames == 2 }
      try await gatewaySide.release()
      try await gatewaySide.send(
        .ended(requestID: 1, sessionID: session.sessionID.bytes, reason: LinkEndReason.aged.rawValue))
      let answer = try await value(of: waiting)
      #expect(answer.status == .ok, "answered \(answer.problem?.reason ?? "no Problem")")
      if answer.status == .ok {
        #expect(try response(to: answer, in: session)?.body == Data("/models".utf8))
      }
      #expect(
        try await client.frame(junk(.request, session.sessionID, counter: 2)).problem?.reason
          == "session_unknown")
    }
    try await gatewaySide.drop()
  }
  #expect(scene.frames(.opened) == 2)
  #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  let closed = scene.log.lines("session_closed")
  #expect(closed.map { $0["reason"]?.description } == ["responder_ended"])
  #expect(closed.first?["responder_reason"]?.description == "aged")
  #expect(gatewaySide.ended.isEmpty)
  #expect(gatewaySide.frames == 2)
}

/// A gateway that opens a session's `close` acknowledges it with 204, then sends its `ended`, `peer_closed`, at once.
/// The acknowledgment settles the close as the coordinator reads it, which ends the session as `peer_closed`, so the
/// device's close is answered 204 even when the request waiting on it resumes only after the `ended` was read. The
/// `ended` then finds the session ended, and the gateway is told nothing back.
@Test(.timeLimit(.minutes(1))) func aCloseAcknowledgedThenEndedAtOnceIsAnsweredNoContent() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  let armed = Mutex(false)
  try await scene.serving(interleaving: untilSessionEnded(scene, armed: { armed.withLock { $0 } })) { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      let close = try #require(session.close())
      gatewaySide.hold()
      armed.withLock { $0 = true }
      let waiting = Task {
        try await CerebryteCoordinatorTests.client(port) { other in try await other.frame(close) }
      }
      try await eventually { gatewaySide.frames == 2 }
      try await gatewaySide.release()
      try await gatewaySide.send(
        .ended(requestID: 1, sessionID: session.sessionID.bytes, reason: LinkEndReason.peerClosed.rawValue))
      let answer = try await value(of: waiting)
      #expect(answer.status == .noContent, "answered \(answer.problem?.reason ?? "no Problem")")
      #expect(
        try await client.frame(junk(.request, session.sessionID, counter: 2)).problem?.reason
          == "session_unknown")
    }
    try await gatewaySide.drop()
  }
  #expect(scene.frames(.opened) == 2)
  #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  #expect(scene.log.closeReasons == ["peer_closed"])
  #expect(gatewaySide.ended.isEmpty)
  #expect(gatewaySide.frames == 2)
}

/// A gateway that ends a session as its hello's accept goes out sends the accept, then its `ended`, at once. Whichever
/// the coordinator settles first, the accept reaches the initiator, whose finish is then answered `session_unknown`,
/// and the session ends once, pending, as `responder_ended`: its hello counted once, unfinished.
@Test(.timeLimit(.minutes(1))) func anAcceptFollowedAtOnceByItsEndedStillReachesItsInitiator() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  let armed = Mutex(true)
  try await scene.serving(interleaving: untilSessionEnded(scene, armed: { armed.withLock { $0 } })) { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let handshake = try scene.initiator()
      gatewaySide.hold()
      let opening = Task {
        try await CerebryteCoordinatorTests.client(port) { other in try await other.hello(handshake.hello) }
      }
      try await eventually { gatewaySide.hellos == 1 }
      try await gatewaySide.release()
      try await gatewaySide.send(
        .ended(
          requestID: 1, sessionID: handshake.sessionID.bytes, reason: LinkEndReason.rosterChanged.rawValue))
      let accepted = try await value(of: opening)
      #expect(accepted.status == .ok)
      armed.withLock { $0 = false }
      let (_, finish) = try handshake.accept(accepted.bytes)
      #expect(try await client.frame(finish).problem?.reason == "session_unknown")
    }
    try await gatewaySide.drop()
  }
  #expect(scene.log.closeReasons == ["responder_ended"])
  #expect(scene.metrics.series(MetricCatalog.handshakesTotal) == [["result": "unfinished"]: 1])
  #expect(gatewaySide.ended.isEmpty)
  #expect(gatewaySide.frames == 0)
}

// MARK: Adversarial

/// Frames that are not the initiator's, or come too late, reach no gateway or move nothing: one over the largest a
/// frame may be is refused by its size, one not laid out as a frame is refused before it is forwarded, a gateway's
/// Problem is passed back with only its reason and moves no counter, and a frame after the session's close finds no
/// session.
@Test(.timeLimit(.minutes(1))) func forgedOversizedAndLateFramesMoveNothing() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      let id = session.sessionID
      let oversized = junk(.request, id, counter: 1) + Data(count: Frame.maximumCount)
      #expect(try await client.frame(oversized).status == .contentTooLarge)
      let unaligned = junk(.request, id, counter: 1).dropLast()
      let malformed = try await client.frame(Data(unaligned))
      #expect(malformed.status == .badRequest)
      #expect(malformed.problem?.reason == "frame_refused")
      #expect(gatewaySide.frames == 1)

      let genuine = try session.seal(echoRequest)
      gatewaySide.forgeNextAnswer(
        LinkReply(status: 503, body: Data(#"{"reason":"verification_busy","rosters":["AA=="]}"#.utf8)))
      let passed = try await client.frame(genuine)
      #expect(passed.status == .serviceUnavailable)
      #expect(passed.headers[.retryAfter] == "5")
      let members = try JSONSerialization.jsonObject(with: passed.bytes) as? [String: Any]
      #expect(members?.keys.sorted() == ["reason"])
      #expect(passed.problem?.reason == "verification_busy")
      // The Problem moved no counter: the same bytes open.
      let answered = try await client.frame(genuine)
      #expect(answered.status == .ok)
      #expect(scene.frames(.opened) == 2)

      let close = try #require(session.close())
      #expect(try await client.frame(close).status == .noContent)
      let late = try await client.frame(junk(.request, id, counter: 2))
      #expect(late.problem?.reason == "session_unknown")
      #expect(gatewaySide.frames == 4)
    }
    try await gatewaySide.drop()
  }
}

/// An answer to a written frame that the coordinator cannot pass on, such as one whose frame is not the session's next
/// or names another session, that is neither a frame nor a Problem, or a Problem over the 64 KiB a Problem may hold,
/// leaves unknown whether the frame opened: the session ends as `answer_lost`, told to the gateway, and the frame, and
/// the session's next one, unforwarded, are answered `session_unknown`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["another counter", "another session", "no frame", "no problem", "an oversized problem"])
func aMalformedAnswerEndsItsSessionAsAnswerLost(answer kind: String) async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      let id = session.sessionID
      let elsewhere = try #require(SessionID(bytes: Data(repeating: 3, count: SessionID.count)))
      let forged =
        switch kind {
        case "another counter": LinkReply(status: 200, body: junk(.response, id, counter: 7))
        case "another session": LinkReply(status: 200, body: junk(.response, elsewhere, counter: 0))
        case "no frame": LinkReply(status: 200, body: Data("no frame".utf8))
        case "an oversized problem":
          LinkReply(status: 503, body: problem(count: SessionService.problemLimit + 1))
        default: LinkReply(status: 418, body: Data("not a problem".utf8))
        }
      gatewaySide.forgeNextAnswer(forged)
      let lost = try await client.frame(try session.seal(echoRequest))
      #expect(lost.status == .unauthorized)
      #expect(lost.problem?.reason == "session_unknown")
      try await eventually { !gatewaySide.ended.isEmpty }
      #expect(gatewaySide.ended.map(\.endedReason) == [LinkEndReason.answerLost.rawValue])
      #expect(gatewaySide.ended.first.map(\.endedSession) == id.bytes)
      #expect(scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
      #expect(scene.frames(.answerLost) == 1)
      #expect(try await client.frame(junk(.request, id, counter: 2)).problem?.reason == "session_unknown")
      #expect(gatewaySide.frames == 2)
    }
    try await gatewaySide.drop()
  }
  #expect(scene.log.closeReasons == ["answer_lost"])
}

/// A well-formed Problem, `verification_busy`, whose `detail` pads it to `count` bytes.
private func problem(count: Int) -> Data {
  let empty = Data(#"{"reason":"verification_busy","detail":""}"#.utf8)
  return Data(
    #"{"reason":"verification_busy","detail":"\#(String(repeating: "x", count: count - empty.count))"}"#.utf8)
}

/// A Problem as large as a Problem may be is passed back to the initiator, and moves nothing.
@Test(.timeLimit(.minutes(1))) func aProblemAtItsLimitIsPassedBack() async throws {
  let scene = try await RoutedScene()
  let gatewaySide = FakeGateway(scene)
  try await scene.serving { port in
    try await gatewaySide.link(port)
    try await client(port) { client in
      let session = try await client.openSession(try scene.initiator())
      let largest = problem(count: SessionService.problemLimit)
      #expect(largest.count == SessionService.problemLimit)
      gatewaySide.forgeNextAnswer(LinkReply(status: 503, body: largest))
      let genuine = try session.seal(echoRequest)
      let passed = try await client.frame(genuine)
      #expect(passed.status == .serviceUnavailable)
      #expect(passed.problem?.reason == "verification_busy")
      #expect(try response(to: try await client.frame(genuine), in: session)?.body == Data("/models".utf8))
    }
    try await gatewaySide.drop()
  }
  #expect(scene.frames(.answerLost) == nil)
}

extension LinkMessage {
  /// An `ended`'s reason; empty for any other message.
  fileprivate var endedReason: String {
    guard case .ended(_, _, let reason) = self else { return "" }
    return reason
  }

  /// The session an `ended` names; empty for any other message.
  fileprivate var endedSession: Data {
    guard case .ended(_, let sessionID, _) = self else { return Data() }
    return sessionID
  }
}
