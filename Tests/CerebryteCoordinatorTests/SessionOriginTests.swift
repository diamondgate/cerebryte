import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import OpenAPIRuntime
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// A session is bound to the listener its hello arrived on, its origin, which only the coordinator knows: a frame from
// another finds no session, and an operation a relay may not ask is refused in a relayed session
// (docs/spec/session.md, "Origin"). There is no relay ingress yet, so these tests give each request its origin as a
// listener would.

/// The coordinator's sessions served over a router with no listener of its own: each request has the origin the test
/// gives it (``arriving(on:_:)``), as a listener would give it, so one store holds the sessions of both origins. Its
/// frames are timed by the coordinator's guarded monotonic clock, as the application's are.
struct ServedFromBothOrigins {
  let store: SessionStore
  /// Held here: the API holds it weakly.
  let sessions: SessionService
  let router: Router<BasicRequestContext>

  init(_ scene: ServedScene, log: CapturedLog = CapturedLog()) throws {
    let coordinator = scene.coordinator
    let queue = coordinator.queue
    let clockGuard = coordinator.clockGuard
    let logger = Logger(label: "test") { _ in log }
    let key = scene.fleet.key(SessionScene.coordinatorID)
    let settings = SessionSettings()
    store = SessionStore(
      settings: settings, clock: clockGuard.clock, signingClock: clockGuard.rawClock,
      roster: { queue.heldRoster }, replayStore: queue.replayStore, metrics: queue.metrics,
      alerts: alertSink(logger, metrics: queue.metrics), logger: logger,
      frameFreshness: JobObjects.heartbeatFreshness, elapsed: { clockGuard.elapsed })
    let handlers = RecordedHandlers()
    sessions = SessionService(
      store: store,
      responder: ResponderIdentity(
        queue: queue, loadKey: { _ in key }, clock: clockGuard.clock, logger: logger,
        failureLogWindow: settings.refusalAlertWindowSeconds),
      handlers: handlers, logger: logger)
    router = Router()
    router.add(middleware: FrameConnectionMiddleware(path: "/sessions/frames"))
    try CoordinatorAPI(
      queue: queue, clock: testClock(clockGuard), sessions: sessions, limits: coordinator.limits(),
      logger: logger
    ).registerHandlers(
      on: RecordingTransport(transport: router, recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  }

  /// Tests the router, as `test(.router, _:)` does: each request comes from where ``arriving(on:_:)`` says.
  func test<Value>(_ test: @Sendable (any TestClientProtocol) async throws -> Value) async throws -> Value {
    try await Application(router: router).test(.router, test)
  }
}

/// Runs `body` with each request it makes through the router's test framework arriving on `origin`'s listener: that
/// framework answers each in a child task of its caller's.
func arriving<T>(on origin: RequestOrigin, _ body: () async throws -> T) async rethrows -> T {
  try await RequestOrigin.$current.withValue(origin) { try await body() }
}

/// The other origin.
func other(than origin: RequestOrigin) -> RequestOrigin { origin == .direct ? .relay : .direct }

/// `frame` naming a session no one holds: its session id replaced by a random one.
func ofNoSession(_ frame: Data) -> Data {
  var bytes = frame
  let start = MemoryLayout<UInt16>.size + MemoryLayout<UInt8>.size
  bytes.replaceSubrange(
    start..<(start + SessionID.count),
    with: (0..<SessionID.count).map { _ in UInt8.random(in: .min ... .max) })
  return bytes
}

extension SessionResponse {
  fileprivate var reason: String? { (try? JSONDecoder().decode(Problem.self, from: body))?.reason }
}

/// A finish or a frame from another origin than its session's is answered exactly as one naming no session is: the
/// same status, media type and bytes, counted as `session_unknown`. The session goes on on its own origin, its turn
/// and counters as they were: the very frame refused elsewhere is then answered there.
@Test(.timeLimit(.minutes(1)), arguments: [RequestOrigin.direct, .relay])
func aFrameFromAnotherOriginIsAnsweredAsOneOfNoSession(opened origin: RequestOrigin) async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  let served = try ServedFromBothOrigins(scene, log: log)
  let metrics = scene.coordinator.queue.metrics
  let unknown: @Sendable () -> Double = {
    metrics.value(MetricCatalog.envelopeRejectsTotal, ["reason": "session_unknown"]) ?? 0
  }
  let elsewhere = other(than: origin)
  try await served.test { client in
    /// The answers to `frame` and to it naming no session, both from elsewhere: each the other's.
    func refusedElsewhere(_ frame: Data) async throws {
      let counted = unknown()
      let (crossed, none) = try await arriving(on: elsewhere) {
        (
          try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType),
          try await client.post("/sessions/frames", ofNoSession(frame), mediaType: sessionFrameMediaType)
        )
      }
      #expect(crossed.status == .unauthorized)
      #expect(crossed.problem?.reason == "session_unknown")
      #expect(crossed.status == none.status)
      #expect(crossed.headers[.contentType] == none.headers[.contentType])
      #expect(Data(buffer: crossed.body) == Data(buffer: none.body))
      #expect(unknown() == counted + 2)
    }

    let handshake = try scene.initiator()
    let accepted = try await arriving(on: origin) { try await client.post("/sessions", handshake.hello) }
    #expect(accepted.status == .ok)
    let (session, finish) = try handshake.accept(Data(buffer: accepted.body))
    try await refusedElsewhere(finish)
    let finished = try await arriving(on: origin) {
      try await client.post("/sessions/frames", finish, mediaType: sessionFrameMediaType)
    }
    #expect(finished.status == .noContent)

    let frame = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
    try await refusedElsewhere(frame)
    let answer = try await arriving(on: origin) {
      try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType)
    }
    #expect(answer.status == .ok)
    guard case .response(let response) = try session.open(Data(buffer: answer.body)) else {
      throw SessionSceneError.unexpected("no response")
    }
    #expect(response.status == 200)
    let closed = try await arriving(on: origin) {
      try await client.post(
        "/sessions/frames", try #require(session.close()), mediaType: sessionFrameMediaType)
    }
    #expect(closed.status == .noContent)
  }
  let ended = try #require(log.lines("session_closed").first)
  #expect(ended["reason"]?.description == "peer_closed")
  #expect(ended["frames_in"]?.description == "3")
  #expect(ended["frames_out"]?.description == "1")
  #expect(log.lines("session_closed").count == 1)
}

/// In a relayed session, each operation a relay may not carry is refused 400 `transport_not_allowed`, before anything
/// of it runs, and the session goes on; in a direct one, none is: one a session never carries is refused
/// `session_not_allowed`, and the relay admission record, which a session may carry, is answered. Every such operation
/// the coordinator compiles in is tried, so the guard `everyOperationARelayMayNotCarryIsRefusedOnTheRelay` holds for
/// what the dispatcher does.
@Test(.timeLimit(.minutes(1)))
func inARelayedSessionEachOperationARelayMayNotCarryIsRefusedAndTheSessionGoesOn() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  let served = try ServedFromBothOrigins(scene, log: log)
  let restricted = RecordedHandlers.routes.filter { $0.value.transport != .any }
  #expect(!restricted.isEmpty)
  try await served.test { client in
    for origin in [RequestOrigin.relay, .direct] {
      let session = try await arriving(on: origin) { try await client.openSession(try scene.initiator()) }
      for (route, rule) in restricted {
        let request = SessionRequest(
          method: route.method.rawValue, path: path(route.path),
          contentType: route.method == .get ? nil : signedObjectMediaType,
          body: route.method == .get ? Data() : try scene.fleet.directoryRequest(rosterVersion: 2))
        // Outside #require: Swift 6.4 otherwise fails to compile the read below (#284).
        let sent = try await arriving(on: origin) { try await client.send(request, in: session) }
        let response = try #require(sent, "\(rule.operation)")
        #expect(response.status == 400, "\(origin) \(rule.operation)")
        switch (origin, rule.use) {
        case (.relay, _):
          #expect(response.reason == "transport_not_allowed", "\(origin) \(rule.operation)")
        case (.direct, .never):
          #expect(response.reason == "session_not_allowed", "\(origin) \(rule.operation)")
        case (.direct, _):
          // Answered, and refused for its body, a directory request, never for where it came from.
          #expect(
            !["transport_not_allowed", "session_not_allowed"].contains(response.reason),
            "\(origin) \(rule.operation)")
        }
        let read = try await arriving(on: origin) { try await client.read("/jobs", in: session) }
        #expect(read?.status == 200, "\(origin) \(rule.operation)")
      }
    }
  }
  // Each refusal counted once, the relayed session's alone, and logged as made in a session.
  #expect(
    scene.coordinator.queue.metrics.series(MetricCatalog.transportRefusalsTotal)
      == Dictionary(uniqueKeysWithValues: restricted.values.map { (["operation": $0.operation], 1.0) }))
  let lines = log.lines("transport_not_allowed")
  #expect(Set(lines.compactMap { $0["operation"]?.description }) == Set(restricted.values.map(\.operation)))
  #expect(
    lines.allSatisfy { $0["in_session"]?.description == "true" && $0["suppressed"]?.description == "0" })
  #expect(lines.count == restricted.count)
}

/// A hello nothing gave an origin opens a relayed session: a frame of it from the direct listener finds no session,
/// and the session goes on through the relay. An ingress that forgets to set its origin fails closed.
@Test(.timeLimit(.minutes(1))) func aHelloNothingGaveAnOriginOpensARelayedSession() async throws {
  #expect(RequestOrigin.current == nil)
  let scene = try await ServedScene()
  let served = try ServedFromBothOrigins(scene)
  try await served.test { client in
    let session = try await client.openSession(try scene.initiator())
    let frame = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
    let direct = try await arriving(on: .direct) {
      try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType)
    }
    #expect(direct.status == .unauthorized)
    #expect(direct.problem?.reason == "session_unknown")
    let relayed = try await arriving(on: .relay) {
      try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType)
    }
    #expect(relayed.status == .ok)
    guard case .response(let response) = try session.open(Data(buffer: relayed.body)) else {
      throw SessionSceneError.unexpected("no response")
    }
    #expect(response.status == 200)
    // In it, an operation a relay may not ask is refused for its origin.
    let refused = try #require(
      try await client.send(SessionRequest(method: "GET", path: "/enrollment/authority"), in: session))
    #expect(refused.reason == "transport_not_allowed")
  }
}

/// In a relayed session, each operation a session need not carry is answered, as in a direct one: on a relay,
/// `optional` means `required`, and outside a session through a relay each is refused `transport_not_allowed`.
@Test(.timeLimit(.minutes(1))) func inARelayedSessionTheOperationsASessionNeedNotCarryAreAnswered()
  async throws
{
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let served = try ServedFromBothOrigins(scene)
  // In this order: the checkpoint is of the roster published before it.
  let optional = ["readDirectory", "publishRoster", "publishRosterCheckpoint", "publishClockReset"]
  // The relay admission record is `optional` too, but `direct`, so never through a relay, in a session or not
  // (`theRelayAdmissionRecordIsAnsweredDirectBothWaysAndRefusedOnTheRelayBothWays`).
  #expect(
    Set(optional)
      == Set(
        RecordedHandlers.routes.values.filter { $0.use == .optional && $0.transport == .any }
          .map(\.operation)))
  @Sendable func request(for operation: String) throws -> SessionRequest {
    switch operation {
    case "readDirectory": signed("POST", "/directory", try fleet.directoryRequest(rosterVersion: 2))
    case "publishRoster": signed("PUT", "/roster", try scene.successor { $0.minimumEngineVersion = "0.0.2" })
    case "publishRosterCheckpoint":
      signed("PUT", "/roster/checkpoint", try fleet.checkpoint(of: try scene.held.roster))
    case "publishClockReset":
      signed(
        "PUT", "/nodes/\(Fleet.mac)/clock-reset",
        try fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 600))
    default: throw SessionSceneError.unexpected(operation)
    }
  }
  try await served.test { client in
    let session = try await arriving(on: .relay) { try await client.openSession(try scene.initiator()) }
    for operation in optional {
      let outside = try request(for: operation)
      let refused = try await arriving(on: .relay) {
        try await client.execute(
          uri: outside.path, method: try #require(HTTPRequest.Method(outside.method)),
          headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: outside.body))
      }
      #expect(refused.status == .badRequest, "\(operation)")
      #expect(refused.problem?.reason == "transport_not_allowed", "\(operation)")
      let response = try #require(
        try await arriving(on: .relay) { try await client.send(try request(for: operation), in: session) },
        "\(operation)")
      #expect(response.status == 200, "\(operation) \(response.reason ?? "")")
    }
  }
}

/// The relay admission record says whom the relay admits, so it is `direct`: answered on the direct listener in a
/// session and outside one, and refused 400 `transport_not_allowed` through a relay in a session and outside one,
/// before anything of it runs.
@Test(.timeLimit(.minutes(1)))
func theRelayAdmissionRecordIsAnsweredDirectBothWaysAndRefusedOnTheRelayBothWays() async throws {
  let scene = try await ServedScene()
  let served = try ServedFromBothOrigins(scene)
  let roster = try scene.held.roster
  let first = try scene.fleet.relayAdmission(of: roster)
  let second = try scene.fleet.relayAdmission(of: roster, issuedAt: Fleet.start + 1)
  try await served.test { client in
    let relayed = try await arriving(on: .relay) { try await client.openSession(try scene.initiator()) }
    let direct = try await arriving(on: .direct) { try await client.openSession(try scene.initiator()) }
    for record in [first, second] {
      let outside = try await arriving(on: .relay) { try await client.put("/relay/admission", record) }
      #expect(outside.status == .badRequest)
      #expect(outside.problem?.reason == "transport_not_allowed")
      let inside = try #require(
        try await arriving(on: .relay) {
          try await client.send(signed("PUT", "/relay/admission", record), in: relayed)
        })
      #expect(inside.status == 400)
      #expect(inside.reason == "transport_not_allowed")
    }
    #expect(await scene.coordinator.queue.heldRelayAdmission() == nil)
    let outside = try await arriving(on: .direct) { try await client.put("/relay/admission", first) }
    #expect(outside.status == .ok)
    #expect(await scene.coordinator.queue.heldRelayAdmission() == first)
    let inside = try #require(
      try await arriving(on: .direct) {
        try await client.send(signed("PUT", "/relay/admission", second), in: direct)
      })
    #expect(inside.status == 200)
    #expect(await scene.coordinator.queue.heldRelayAdmission() == second)
  }
  #expect(
    scene.coordinator.queue.metrics.value(
      MetricCatalog.transportRefusalsTotal, ["operation": "publishRelayAdmission"]) == 4)
}
