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
import NIOCore
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue
@testable import CerebryteSessionServer

// Sessions are always required (docs/spec/session.md, "Use"): each read, and each signed operation but five, is refused
// outside a session from its operation, before its body is read. The five exceptions, the session operations,
// enrollment and the health check are answered outside a session.

/// The signed operations answered outside a session as well as inside one: the directory read, and the authority's
/// roster, roster checkpoint, clock reset and relay admission record.
private let answeredOutside: Set<String> = [
  "readDirectory", "publishRoster", "publishRosterCheckpoint", "publishClockReset", "publishRelayAdmission",
]

/// The signed operations refused outside a session, from their operation.
private let refusedOutside: Set<String> = [
  "submitJob", "cancelJob", "claimJob", "startAttempt", "reportAttemptResult", "reportHeartbeat",
  "reportNodeMetrics", "setSchedulingTuning", "publishPrekey",
]

/// The reads, refused outside a session from their operation, and again by their handler for want of a reader.
private let reads: Set<String> = [
  "listJobs", "getJob", "getSchedulingTuning", "getMetrics", "getMetricsText", "getNodeMetricsReport",
]

/// The operations a session never carries: its own three, the seven of enrollment and the health check.
private let neverInASession: Set<String> = [
  "getSessionResponder", "openSession", "exchangeSessionFrame", "getEnrollmentAuthority",
  "publishEnrollmentPrekey",
  "openEnrollmentToken", "submitEnrollmentRequest", "listPendingEnrollmentRequests",
  "storeEnrollmentResponse",
  "getEnrollmentResponse", "getHealth",
]

/// The operations answered only from the direct listener, never through a relay: enrollment's, and the relay admission
/// record, which says whom the relay admits.
private let directOnly: Set<String> = [
  "getEnrollmentAuthority", "publishEnrollmentPrekey", "openEnrollmentToken", "submitEnrollmentRequest",
  "listPendingEnrollmentRequests", "storeEnrollmentResponse", "getEnrollmentResponse",
  "publishRelayAdmission",
]

/// The media type `operation`'s request takes, so that its request reaches its handler; nil for a read.
private func mediaType(of route: RecordedHandlers.Route, _ operation: String) -> String? {
  switch operation {
  case _ where route.method == .get: nil
  case "submitEnrollmentRequest": "application/vnd.cerebryte.enrollment-request"
  case "exchangeSessionFrame": "application/vnd.cerebryte.session-frame"
  default: signedObjectMediaType
  }
}

/// How the handler recorded for `route` answers a request outside a session from `origin`, or with no origin when it
/// is nil, with `body`: its status and its problem's reason, if any.
private func answer(
  _ handlers: RecordedHandlers, _ route: RecordedHandlers.Route, _ operation: String,
  from origin: RequestOrigin?,
  body: HTTPBody?
) async throws -> (status: Int, reason: String?) {
  let concrete = path(route.path)
  let match = try #require(handlers.match(route.method, concrete), "\(concrete)")
  var fields = HTTPFields()
  if let mediaType = mediaType(of: route, operation) { fields[.contentType] = mediaType }
  let (response, responseBody) = try await RequestOrigin.$current.withValue(origin) {
    try await match.handler(
      HTTPRequest(method: route.method, scheme: nil, authority: nil, path: concrete, headerFields: fields),
      route.method == .get ? nil : body, match.metadata)
  }
  let bytes = try await Data(collecting: responseBody ?? HTTPBody(), upTo: 1 << 20)
  return (Int(response.status.code), (try? JSONDecoder().decode(Problem.self, from: bytes))?.reason)
}

/// `template` with a value for each of its parameters.
func path(_ template: String) -> String {
  template.replacingOccurrences(of: "{attempt}", with: "1")
    .replacingOccurrences(of: "{jobId}", with: "0f")
    .replacingOccurrences(of: "{nodeId}", with: Fleet.mac)
    .replacingOccurrences(of: "{tokenId}", with: UUID().uuidString.lowercased())
    .replacingOccurrences(of: "{requestId}", with: UUID().uuidString.lowercased())
}

/// A body that records whether anything read it, and gives `bytes` to whatever does.
private final class ObservedBody: AsyncSequence, Sendable {
  typealias Element = ArraySlice<UInt8>

  private let bytes: Data
  private let reads = Mutex(0)

  init(_ bytes: Data) { self.bytes = bytes }

  var wasRead: Bool { reads.withLock { $0 > 0 } }

  var body: HTTPBody { HTTPBody(self, length: .unknown, iterationBehavior: .single) }

  struct AsyncIterator: AsyncIteratorProtocol {
    let observed: ObservedBody
    var given = false

    mutating func next() async throws -> ArraySlice<UInt8>? {
      observed.reads.withLock { $0 += 1 }
      guard !given else { return nil }
      given = true
      return ArraySlice(observed.bytes)
    }
  }

  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(observed: self) }
}

/// A valid signed object for each operation refused outside a session, such as its route takes: one that would be
/// verified, recorded and charged if anything read it.
private func object(for operation: String, _ fleet: Fleet) throws -> Data {
  switch operation {
  case "submitJob": try fleet.jobSpec()
  case "cancelJob": try fleet.cancel("0f")
  case "claimJob": try fleet.claim()
  case "startAttempt": try fleet.start("0f", attempt: 1)
  case "reportAttemptResult": try fleet.result("0f", attempt: 1, outcome: .succeeded, exitCode: 0)
  case "reportHeartbeat": try fleet.heartbeat()
  case "reportNodeMetrics": try fleet.nodeMetrics()
  case "setSchedulingTuning": try fleet.tuning()
  case "publishPrekey": try fleet.prekey(key: try PrekeyPrivateKey())
  default: throw SessionSceneError.unexpected(operation)
  }
}

/// Whether the coordinator recorded `object` against replay: whether it checked its signatures and took it.
private func isRecorded(_ object: Data, in coordinator: Coordinator) throws -> Bool {
  let header = try SignedObject(parsing: object).header
  return try coordinator.queue.replayStore.contains(
    ReplayKey(signer: header.signer, uniqueID: header.uniqueID), at: coordinator.fleet.clock.now())
}

/// Outside a session, each signed operation that must travel in one is refused `session_required` before anything of
/// its body is read, on the direct listener and through a relay alike: a valid signed object, which nothing reads, so
/// no signature of it is checked, nothing of it is recorded against replay and nothing is charged to its signer's
/// budget. Each refusal is counted.
@Test(.timeLimit(.minutes(1)), arguments: [RequestOrigin.direct, .relay])
func outsideASessionEachSignedOperationThatMustTravelInOneIsRefusedBeforeItsBodyIsRead(
  from origin: RequestOrigin
) async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let logger = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() }
  var settings = RateLimitSettings()
  settings.requestsPerMinute = 60
  settings.verificationsMaximum = 1
  let limits = coordinator.limits(settings, logger: logger)
  let api = CoordinatorAPI(
    queue: coordinator.queue, clock: testClock(coordinator.clockGuard), sessions: nil, limits: limits,
    logger: logger)
  let handlers = RecordedHandlers()
  try api.registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  // With the one verification taken, an operation that checked a signature in one would be refused for it instead.
  #expect(limits.verifications.take(.readDirectory))
  defer { limits.verifications.give() }
  var refused: Set<String> = []
  for (route, rule) in RecordedHandlers.routes where refusedOutside.contains(rule.operation) {
    let signed = try object(for: rule.operation, fleet)
    let observed = ObservedBody(signed)
    let concrete = path(route.path)
    let match = try #require(handlers.match(route.method, concrete), "\(concrete)")
    let (response, body) = try await RequestOrigin.$current.withValue(origin) {
      try await match.handler(
        HTTPRequest(
          method: route.method, scheme: nil, authority: nil, path: concrete,
          headerFields: [.contentType: signedObjectMediaType]),
        observed.body, match.metadata)
    }
    let bytes = try await Data(collecting: try #require(body), upTo: 1 << 16)
    #expect(response.status.code == 401, "\(rule.operation)")
    #expect(
      try JSONDecoder().decode(Problem.self, from: bytes).reason == "session_required", "\(rule.operation)")
    #expect(!observed.wasRead, "\(rule.operation) read its body")
    #expect(try !isRecorded(signed, in: coordinator), "\(rule.operation)")
    #expect(
      coordinator.queue.metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": rule.operation]) == 1,
      "\(rule.operation)")
    refused.insert(rule.operation)
  }
  #expect(refused == refusedOutside)
  #expect(coordinator.queue.metrics.series(MetricCatalog.queueRejectionsTotal).isEmpty)
  #expect(coordinator.queue.metrics.series(MetricCatalog.verificationBusyTotal).isEmpty)
  // Each signer's budget is whole: a minute's worth, and not one more.
  for signer in [Fleet.laptop, Fleet.mac] {
    for spent in 0..<60 {
      #expect(limits.rateLimits.charge(.request, to: signer) == nil, "\(signer) \(spent)")
    }
    #expect(limits.rateLimits.charge(.request, to: signer) != nil, "\(signer)")
  }
}

/// The operations answered outside a session on the direct listener are exactly those decided: the session
/// operations, enrollment, the health check and the signed exceptions. Every other is refused `session_required`
/// outside one, from its route, and none `transport_not_allowed`. What the spec says of each is what the coordinator
/// compiles in (`theCompiledSessionRulesAreTheSpecs`), so an annotation that moved moves this too.
@Test(.timeLimit(.minutes(1))) func theOperationsAnsweredOutsideASessionAreTheDecidedOnes() async throws {
  let routes = RecordedHandlers.routes.values
  #expect(Set(routes.filter { $0.use == .never }.map(\.operation)) == neverInASession)
  #expect(Set(routes.filter { $0.use == .optional }.map(\.operation)) == answeredOutside)
  #expect(Set(routes.filter { $0.use == .required }.map(\.operation)) == refusedOutside.union(reads))
  #expect(Set(routes.filter { $0.transport != .any }.map(\.operation)) == directOnly)
  #expect(SessionRequirement.refusedOutsideSessions == refusedOutside.union(reads))

  let coordinator = try Coordinator()
  let handlers = RecordedHandlers()
  try coordinator.api().registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  var answered: Set<String> = []
  for (route, rule) in RecordedHandlers.routes {
    let (_, reason) = try await answer(
      handlers, route, rule.operation, from: .direct, body: HTTPBody(Data("not a signed object".utf8)))
    #expect(reason != "transport_not_allowed", "\(rule.operation)")
    if reason != "session_required" { answered.insert(rule.operation) }
  }
  #expect(answered == neverInASession.union(answeredOutside))
}

/// On a listener bound beyond loopback, over HTTP, outside a session, every route but the decided ones is refused 401
/// `session_required`, as on loopback, and the decided ones are answered as the direct listener's, never refused as a
/// relay's: where the coordinator listens changes nothing it answers.
@Test(
  .timeLimit(.minutes(1)),
  .enabled(if: addressBeyondLoopback() != nil, "this host has no address beyond loopback to listen on"))
func onADirectListenerOnlyTheDecidedOperationsAreAnsweredOutsideASession() async throws {
  let host = try #require(addressBeyondLoopback())
  let coordinator = try Coordinator()
  let listening = Mutex<Int?>(nil)
  let application = try coordinator.application(
    .init(host: host, port: 0), log: CapturedLog(),
    onServerRunning: { socket in listening.withLock { $0 = socket.localAddress?.port } })
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listening.withLock { $0 } != nil }
  let port = try #require(listening.withLock { $0 })
  var answered: Set<String> = []
  for (route, rule) in RecordedHandlers.routes {
    var headers = HTTPFields()
    if let mediaType = mediaType(of: route, rule.operation) { headers[.contentType] = mediaType }
    // A client of its own for each request: a refusal may close its connection.
    let client = TestClient(host: host, port: port, configuration: .init(timeout: .seconds(20)))
    client.connect()
    let response = try await client.execute(
      .init(
        path(route.path), method: route.method, headers: headers,
        body: route.method == .get ? nil : ByteBuffer(string: "not a signed object")))
    try await client.shutdown()
    let reason = response.body.flatMap { try? JSONDecoder().decode(Problem.self, from: Data(buffer: $0)) }?
      .reason
    if reason == "session_required" {
      #expect(response.status == .unauthorized, "\(rule.operation)")
    } else {
      // Answered as the direct listener's: a request given no origin would be refused as a relay's.
      #expect(reason != "transport_not_allowed", "\(rule.operation)")
      answered.insert(rule.operation)
    }
  }
  #expect(answered == neverInASession.union(answeredOutside))
}

/// Through a relay, outside a session, the operations a relay may not carry (enrollment) and those a session need not
/// carry (`optional`) are refused 400 `transport_not_allowed`, before their body is read, so nothing of it is
/// checked, recorded or charged; on a relay, `optional` means `required`. Those that must travel in a session are
/// refused `session_required` as on the direct listener, and the health check and the session operations are
/// answered.
@Test(.timeLimit(.minutes(1))) func throughARelayOutsideASessionOnlyTheHealthCheckAndTheSessionsAreAnswered()
  async throws
{
  let coordinator = try Coordinator()
  let handlers = RecordedHandlers()
  try coordinator.api().registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  var refusedForTransport: Set<String> = []
  var answered: Set<String> = []
  for (route, rule) in RecordedHandlers.routes {
    let observed = ObservedBody(Data("not a signed object".utf8))
    let (status, reason) = try await answer(
      handlers, route, rule.operation, from: .relay, body: observed.body)
    switch reason {
    case "transport_not_allowed":
      #expect(status == 400, "\(rule.operation)")
      #expect(!observed.wasRead, "\(rule.operation) read its body")
      refusedForTransport.insert(rule.operation)
    case "session_required":
      #expect(!observed.wasRead, "\(rule.operation) read its body")
    default:
      answered.insert(rule.operation)
    }
  }
  #expect(refusedForTransport == answeredOutside.union(directOnly))
  #expect(answered == neverInASession.subtracting(directOnly))
  #expect(
    coordinator.queue.metrics.series(MetricCatalog.transportRefusalsTotal)
      == Dictionary(uniqueKeysWithValues: refusedForTransport.map { (["operation": $0], 1.0) }))
  #expect(coordinator.queue.metrics.series(MetricCatalog.queueRejectionsTotal).isEmpty)
  #expect(coordinator.queue.metrics.series(MetricCatalog.verificationBusyTotal).isEmpty)
}

/// A request nothing gave an origin is answered as a relay's: outside a session, each operation a relay may not ask
/// there, enrollment's and those a session need not carry, is refused `transport_not_allowed`, before its body is
/// read. An ingress that forgets to set its origin fails closed.
@Test(.timeLimit(.minutes(1))) func aRequestNothingGaveAnOriginIsRefusedWhatARelayMayNotAsk() async throws {
  #expect(RequestOrigin.current == nil)
  let coordinator = try Coordinator()
  let handlers = RecordedHandlers()
  try coordinator.api().registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  var refused: Set<String> = []
  for (route, rule) in RecordedHandlers.routes where rule.transport == .direct || rule.use == .optional {
    let observed = ObservedBody(Data("not a signed object".utf8))
    let (status, reason) = try await answer(handlers, route, rule.operation, from: nil, body: observed.body)
    #expect(status == 400, "\(rule.operation)")
    #expect(reason == "transport_not_allowed", "\(rule.operation)")
    #expect(!observed.wasRead, "\(rule.operation) read its body")
    refused.insert(rule.operation)
  }
  #expect(refused == directOnly.union(answeredOutside))
}

/// A refusal for the origin is counted every time and logged at most once a minute per operation, with the refusals
/// not logged since: anyone who reaches a relay can send one, as often as they like.
@Test(.timeLimit(.minutes(1))) func transportRefusalsAreLoggedOnceAMinutePerOperation() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let handlers = RecordedHandlers()
  try coordinator.api(logger: Logger(label: "test") { _ in log }).registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  let directory = RecordedHandlers.Route(method: .post, path: "/directory")
  let roster = RecordedHandlers.Route(method: .put, path: "/roster")
  var reasons: [String?] = []
  for (route, operation) in [
    (directory, "readDirectory"), (directory, "readDirectory"), (directory, "readDirectory"),
    (roster, "publishRoster"),
  ] {
    reasons.append(try await answer(handlers, route, operation, from: .relay, body: HTTPBody()).reason)
  }
  coordinator.fleet.clock.advance(by: 60)
  reasons.append(
    try await answer(handlers, directory, "readDirectory", from: .relay, body: HTTPBody()).reason)
  #expect(reasons == Array(repeating: "transport_not_allowed", count: 5))
  #expect(
    log.lines("transport_not_allowed").map {
      [$0["operation"], $0["in_session"], $0["suppressed"]].map { $0?.description }
    } == [
      ["readDirectory", "false", "0"], ["publishRoster", "false", "0"], ["readDirectory", "false", "2"],
    ])
  let metrics = coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.transportRefusalsTotal, ["operation": "readDirectory"]) == 4)
  #expect(metrics.value(MetricCatalog.transportRefusalsTotal, ["operation": "publishRoster"]) == 1)
}

/// A request the coordinator's own listener takes arrives as the direct listener's, through the router the coordinator
/// serves: outside a session, each operation a relay could not ask there (the signed exceptions and enrollment) is
/// answered, never refused `transport_not_allowed`; inside a session the listener opened, an operation a relay may not
/// carry is refused only as one no session carries, or answered, as the relay admission record is.
@Test(.timeLimit(.minutes(1))) func theDirectListenersRequestsArriveAsDirect() async throws {
  let scene = try await ServedScene()
  let relayed = RecordedHandlers.routes.filter { !$0.value.admits(from: .relay, inSession: false) }
  #expect(Set(relayed.values.map(\.operation)) == answeredOutside.union(directOnly))
  try await scene.application().test(.router) { client in
    for (route, rule) in relayed {
      var headers = HTTPFields()
      if let mediaType = mediaType(of: route, rule.operation) { headers[.contentType] = mediaType }
      let outside = try await client.execute(
        uri: path(route.path), method: route.method, headers: headers,
        body: route.method == .get ? nil : ByteBuffer(string: "not a signed object"))
      #expect(outside.problem?.reason != "transport_not_allowed", "\(rule.operation)")
      #expect(outside.problem?.reason != "session_required", "\(rule.operation)")
    }
    let session = try await client.openSession(try scene.initiator())
    for (route, rule) in relayed where rule.transport != .any {
      let request = SessionRequest(
        method: route.method.rawValue, path: path(route.path),
        contentType: mediaType(of: route, rule.operation),
        body: Data(route.method == .get ? [] : Array("not a signed object".utf8)))
      let inside = try #require(try await client.send(request, in: session), "\(rule.operation)")
      let reason = (try? JSONDecoder().decode(Problem.self, from: inside.body))?.reason
      #expect(inside.status == 400, "\(rule.operation)")
      if rule.use == .never {
        #expect(reason == "session_not_allowed", "\(rule.operation)")
      } else {
        #expect(reason != "session_not_allowed" && reason != "transport_not_allowed", "\(rule.operation)")
      }
    }
    #expect(try await client.read("/jobs", in: session)?.status == 200)
  }
}

/// A signed request is answered inside a session and refused outside one, the claim long-poll among them: each one
/// that must travel in a session. The directory read, the authority's publications, the health check, the session
/// operations and enrollment are answered outside a session.
@Test(.timeLimit(.minutes(1))) func aSignedRequestIsAnsweredInASessionOnlyButForTheFourExceptions()
  async throws
{
  let scene = try await ServedScene()
  let fleet = scene.fleet
  try await scene.application().test(.router) { client in
    for (route, rule) in RecordedHandlers.routes where refusedOutside.contains(rule.operation) {
      let outside = try await client.execute(
        uri: path(route.path), method: route.method, headers: [.contentType: signedObjectMediaType],
        body: ByteBuffer(bytes: try object(for: rule.operation, fleet)))
      #expect(outside.status == .unauthorized, "\(rule.operation)")
      #expect(outside.problem?.reason == "session_required", "\(rule.operation)")
    }
    let session = try await client.openSession(try scene.initiator())
    #expect(try await client.send(signed("POST", "/jobs", try fleet.jobSpec()), in: session)?.status == 201)
    let node = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let heartbeat = signed("POST", "/nodes/heartbeat", try fleet.heartbeat(rosterVersion: 2))
    #expect(try await client.send(heartbeat, in: node)?.status == 200)

    #expect(try await client.post("/directory", try fleet.directoryRequest(rosterVersion: 2)).status == .ok)
    let successor = try scene.successor { $0.minimumEngineVersion = "0.0.2" }
    #expect(try await client.put("/roster", successor).status == .ok)
    let checkpoint = try fleet.checkpoint(of: try scene.held.roster)
    #expect(try await client.put("/roster/checkpoint", checkpoint).status == .ok)
    #expect(
      try await client.put(
        "/nodes/\(Fleet.mac)/clock-reset", try fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 600)
      ).status == .ok)
    #expect(try await client.execute(uri: "/health", method: .get).status == .ok)
    #expect(try await client.execute(uri: "/sessions/responder", method: .get).status == .ok)
    #expect(try await client.execute(uri: "/enrollment/authority", method: .get).status == .notFound)
  }
}

/// A worker of an earlier release sends its requests over plain HTTP, outside a session: a live coordinator refuses
/// each `session_required`, and carries out nothing of it.
@Test(.timeLimit(.minutes(1))) func aPlainWorkerRequestIsRefusedAsSessionRequired() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let key = fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(.init(port: 0), responderKey: { _ in key }).test(.live) { client in
    let requests: [(String, HTTPRequest.Method, Data)] = [
      ("/nodes/heartbeat", .post, try fleet.heartbeat(rosterVersion: 2)),
      ("/attempts/claim", .post, try fleet.claim(waitSeconds: 20)),
      ("/jobs/0f/attempts/1/start", .post, try fleet.start("0f", attempt: 1)),
      (
        "/jobs/0f/attempts/1/result", .post,
        try fleet.result("0f", attempt: 1, outcome: .succeeded, exitCode: 0)
      ),
      ("/prekeys", .put, try fleet.prekey(key: try PrekeyPrivateKey(), rosterVersion: 2)),
      ("/nodes/metrics", .put, try fleet.nodeMetrics(rosterVersion: 2)),
    ]
    for (uri, method, object) in requests {
      let answer = try await client.execute(
        uri: uri, method: method, headers: [.contentType: signedObjectMediaType],
        body: ByteBuffer(bytes: object))
      #expect(answer.status == .unauthorized, "\(uri)")
      #expect(answer.problem?.reason == "session_required", "\(uri)")
      #expect(try !isRecorded(object, in: scene.coordinator), "\(uri)")
    }
  }
  #expect(await scene.coordinator.queue.waitingClaims == 0)
}

/// A refusal is counted every time and logged at most once a minute per operation, with the refusals not logged
/// since: anyone can send one, as often as they like.
@Test(.timeLimit(.minutes(1))) func refusalsOutsideASessionAreLoggedOnceAMinutePerOperation() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  try await coordinator.application(log: log).test(.router) { client in
    var statuses: [HTTPResponse.Status] = []
    for _ in 0..<3 { statuses.append(try await client.post("/jobs", try fleet.jobSpec()).status) }
    statuses.append(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status)
    fleet.clock.advance(by: 60)
    statuses.append(try await client.post("/jobs", try fleet.jobSpec()).status)
    #expect(statuses == Array(repeating: .unauthorized, count: 5))
  }
  #expect(
    log.lines("session_required").map { [$0["operation"], $0["suppressed"]].map { $0?.description } } == [
      ["submitJob", "0"], ["reportHeartbeat", "0"], ["submitJob", "2"],
    ])
  let metrics = coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": "submitJob"]) == 4)
  #expect(metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": "reportHeartbeat"]) == 1)
}
