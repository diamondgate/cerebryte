import CerebryteAPI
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
import Synchronization
import Testing
import Yams

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// A session's request goes to the generated handler the HTTP router calls, recorded as it is registered
// (docs/spec/session.md, "Use").

/// The coordinator's handlers registered on a router, each recorded.
private func recorded(_ coordinator: Coordinator) throws -> (
  router: Router<BasicRequestContext>, handlers: RecordedHandlers
) {
  let router = Router()
  let handlers = RecordedHandlers()
  try coordinator.api().registerHandlers(
    on: RecordingTransport(transport: router, recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  return (router, handlers)
}

/// Calls the recorded handler `method` and `path` match, as a session's request would reach it.
private func call(
  _ handlers: RecordedHandlers, _ method: HTTPRequest.Method, _ path: String, contentType: String? = nil,
  body: Data? = nil
) async throws -> (status: Int, body: Data) {
  let match = try #require(handlers.match(method, path), "\(method) \(path)")
  var fields = HTTPFields()
  if let contentType { fields[.contentType] = contentType }
  let (response, responseBody) = try await match.handler(
    HTTPRequest(method: method, scheme: nil, authority: nil, path: path, headerFields: fields),
    body.map { HTTPBody($0) }, match.metadata)
  var bytes = Data()
  if let responseBody { bytes = try await Data(collecting: responseBody, upTo: 1 << 20) }
  return (response.status.code, bytes)
}

/// The rules the coordinator compiles in are the spec's: every operation, its method, path, permission and session
/// use, and where it may be asked from.
@Test(.timeLimit(.minutes(1))) func theCompiledSessionRulesAreTheSpecs() throws {
  let specURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/CerebryteAPI/openapi.yaml")
  let spec = try #require(try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
  let paths = try #require(spec["paths"] as? [String: [String: Any]])
  var declared: [RecordedHandlers.Route: SessionRoute] = [:]
  for (path, item) in paths {
    for (method, value) in item {
      guard let operation = value as? [String: Any], let id = operation["operationId"] as? String else {
        continue
      }
      let authz = try #require(operation["x-cerebryte-authz"] as? [String: Any], "\(id)")
      let use = try #require(SessionUse(rawValue: authz["session"] as? String ?? ""), "\(id)")
      let transport = try #require(OperationTransport(rawValue: authz["transport"] as? String ?? ""), "\(id)")
      let route = RecordedHandlers.Route(
        method: try #require(HTTPRequest.Method(method.uppercased())), path: path)
      declared[route] = SessionRoute(
        operation: id, permission: try #require(authz["permission"] as? String), use: use,
        transport: transport)
    }
  }
  #expect(declared == RecordedHandlers.routes)
}

/// Every operation a relay may not carry is refused on the relay, inside a session and outside one: sessions are bound
/// to the origin their hello arrived on, and the dispatcher and the API refuse such an operation from a relay, whatever
/// its session use. Every operation is admitted from the direct listener, inside a session and outside one, as far as
/// its origin goes. `inARelayedSessionEachOperationARelayMayNotCarryIsRefusedAndTheSessionGoesOn` and
/// `throughARelayOutsideASessionOnlyTheHealthCheckAndTheSessionsAreAnswered` hold the dispatcher and the API to it.
@Test(.timeLimit(.minutes(1))) func everyOperationARelayMayNotCarryIsRefusedOnTheRelay() {
  let restricted = RecordedHandlers.routes.values.filter { $0.transport != .any }
  #expect(!restricted.isEmpty)
  for route in restricted {
    #expect(
      !route.admits(from: .relay, inSession: true) && !route.admits(from: .relay, inSession: false),
      "\(route.operation) is \(route.transport.rawValue) but a relay could ask it")
  }
  for route in RecordedHandlers.routes.values {
    #expect(
      route.admits(from: .direct, inSession: true) && route.admits(from: .direct, inSession: false),
      "\(route.operation) is refused on the direct listener for its origin")
  }
}

/// A recorded handler answers as the router does: the body, its media type, the path's parameters and the query are
/// decoded and checked by the same generated code, and a read or a signed request answers only when a principal is
/// set, as it is in a session.
@Test(.timeLimit(.minutes(1))) func aRecordedHandlerAnswersAsTheRouterDoes() async throws {
  let coordinator = try Coordinator()
  let (router, handlers) = try recorded(coordinator)
  let spec = try coordinator.fleet.jobSpec()
  let refused = try await RequestOrigin.$current.withValue(.direct) {
    try await call(handlers, .post, "/jobs", contentType: signedObjectMediaType, body: spec)
  }
  #expect(refused.status == 401)
  let submitted = try await inSession {
    try await call(handlers, .post, "/jobs", contentType: signedObjectMediaType, body: spec)
  }
  #expect(submitted.status == 201)
  let job = try JSONDecoder().decode(JobBody.self, from: submitted.body)
  let read = try await inSession(of: Fleet.laptop) {
    try await call(handlers, .get, "/jobs/\(job.job_id)")
  }
  #expect(read.status == 200)
  #expect(try JSONDecoder().decode(JobBody.self, from: read.body).job_id == job.job_id)
  let listed = try await inSession(of: Fleet.laptop) {
    try await call(handlers, .get, "/jobs?limit=1")
  }
  #expect(listed.status == 200)

  // Both from the direct listener, as the coordinator's router has its requests.
  try await RequestOrigin.$current.withValue(.direct) {
    try await Application(router: router).test(.router) { client in
      let cases: [(HTTPRequest.Method, String, String?, Data?)] = [
        (.post, "/jobs", signedObjectMediaType, spec),
        (.post, "/jobs", "text/plain", spec),
        (.get, "/jobs/\(job.job_id)", nil, nil),
        (.get, "/jobs?limit=0", nil, nil),
        (.get, "/jobs/not-a-job-id", nil, nil),
      ]
      for principal in [nil, Fleet.laptop] {
        for (method, path, contentType, body) in cases {
          let (direct, routed) = try await RequestPrincipal.$current.withValue(principal) {
            var headers = HTTPFields()
            if let contentType { headers[.contentType] = contentType }
            return (
              try await call(handlers, method, path, contentType: contentType, body: body),
              try await client.execute(
                uri: path, method: method, headers: headers, body: body.map { ByteBuffer(bytes: $0) })
            )
          }
          #expect(direct.status == Int(routed.status.code), "\(method) \(path) \(principal ?? "-")")
          #expect(direct.body == Data(buffer: routed.body), "\(method) \(path) \(principal ?? "-")")
        }
      }
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aRequestMatchesItsOperationByMethodAndPath() throws {
  let (_, handlers) = try recorded(try Coordinator())
  func operation(_ method: HTTPRequest.Method, _ path: String) -> String? {
    handlers.match(method, path)?.route.operation
  }
  #expect(operation(.get, "/jobs") == "listJobs")
  #expect(operation(.get, "/jobs?state=queued&limit=2") == "listJobs")
  #expect(operation(.post, "/jobs") == "submitJob")
  #expect(operation(.get, "/jobs/abc") == "getJob")
  #expect(handlers.match(.get, "/jobs/abc")?.metadata.pathParameters == ["jobId": "abc"])
  #expect(operation(.post, "/jobs/abc/attempts/2/start") == "startAttempt")
  #expect(
    handlers.match(.post, "/jobs/abc/attempts/2/start")?.metadata.pathParameters == [
      "jobId": "abc", "attempt": "2",
    ])
  #expect(operation(.post, "/enrollment/requests/pending") == "listPendingEnrollmentRequests")
  #expect(operation(.get, "/enrollment/requests/pending/response") == "getEnrollmentResponse")
  #expect(operation(.post, "/sessions") == "openSession")
  #expect(operation(.post, "/sessions/frames") == "exchangeSessionFrame")
  for (method, path) in [
    (HTTPRequest.Method.delete, "/jobs"), (.get, "/jobs/"), (.get, "/jobs/abc/def"), (.get, "/nowhere"),
    (.get, ""),
    (.get, "jobs"), (.get, "/jobs//cancel"), (.post, "/jobs//cancel"),
  ] {
    #expect(operation(method, path) == nil, "\(method) \(path)")
  }
}

/// An operation the compiled rules do not list is refused as it is registered, so the coordinator does not start.
@Test(.timeLimit(.minutes(1))) func anOperationWithoutASessionRuleIsNotRegistered() throws {
  let router = Router()
  let transport = RecordingTransport(transport: router, recorded: RecordedHandlers())
  #expect(throws: UnlistedOperation.self) {
    try transport.register({ _, _, _ in (HTTPResponse(status: .ok), nil) }, method: .get, path: "/unlisted")
  }
}

/// A response whose body is larger than a frame can carry is answered `response_too_large`, not as a failure of its
/// handler.
@Test(.timeLimit(.minutes(1))) func aResponseBodyLargerThanAFrameIsAnsweredTooLarge() async throws {
  let scene = try SessionScene()
  let handlers = RecordedHandlers()
  try handlers.record(
    { _, _, _ in
      (HTTPResponse(status: .ok), HTTPBody(Data(count: Frame.maximumPlaintextCount + 1)))
    }, for: RecordedHandlers.Route(method: .get, path: "/jobs"))
  let roster = scene.roster
  let instruments = sessionInstruments(Logger(label: "test"))
  let sessions = SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: Logger(label: "test"), frameFreshness: JobObjects.heartbeatFreshness)
  let handshake = try scene.initiator()
  let (session, finish) = try handshake.accept(
    try sessions.open(handshake.hello, as: scene.identity, from: .direct))
  _ = try sessions.receive(finish, from: .direct)
  guard
    case .request(let request, let exchange) = try sessions.receive(
      try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  else { throw SessionSceneError.unexpected("no request") }
  let response = try #require(
    await dispatcher(handlers, metrics: instruments.metrics).answer(request, in: exchange))
  #expect(response.status == 500)
  #expect(try JSONDecoder().decode(Problem.self, from: response.body).reason == "response_too_large")
}

/// A dispatcher over `handlers`, counting into `metrics`.
private func dispatcher(
  _ handlers: RecordedHandlers, metrics: MetricRegistry, logger: Logger = Logger(label: "test")
) -> SessionDispatcher {
  SessionDispatcher(
    handlers: handlers,
    transportRefusals: TransportRefusals(elapsed: { .zero }, metrics: metrics, logger: logger), logger: logger
  )
}

/// The dispatcher never runs the handler of an operation its session's origin may not ask: in a relayed session each
/// operation a relay may not carry is refused `transport_not_allowed`, counted, and its handler never called, and in a
/// direct one it is refused only as an operation no session carries, or, the relay admission record, which a session
/// may carry, run. A handler it does run sees the session's origin as the request's.
@Test(.timeLimit(.minutes(1))) func theDispatcherNeverRunsAHandlerItsSessionsOriginMayNotAsk() async throws {
  let scene = try SessionScene()
  let handlers = RecordedHandlers()
  let called = Mutex<[String]>([])
  let origins = Mutex<[RequestOrigin?]>([])
  let restricted = RecordedHandlers.routes.filter { $0.value.transport != .any }
  #expect(!restricted.isEmpty)
  for (route, rule) in restricted {
    try handlers.record(
      { _, _, _ in
        called.withLock { $0.append(rule.operation) }
        return (HTTPResponse(status: .ok), nil)
      }, for: route)
  }
  try handlers.record(
    { _, _, _ in
      origins.withLock { $0.append(RequestOrigin.current) }
      return (HTTPResponse(status: .ok), nil)
    }, for: RecordedHandlers.Route(method: .get, path: "/jobs"))
  let roster = scene.roster
  let instruments = sessionInstruments(Logger(label: "test"))
  let sessions = SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: Logger(label: "test"), frameFreshness: JobObjects.heartbeatFreshness)
  let dispatching = dispatcher(handlers, metrics: instruments.metrics)
  for origin in [RequestOrigin.relay, .direct] {
    let handshake = try scene.initiator()
    let (session, finish) = try handshake.accept(
      try sessions.open(handshake.hello, as: scene.identity, from: origin))
    _ = try sessions.receive(finish, from: origin)
    /// The dispatcher's answer to `request` in the session.
    func answer(_ request: SessionRequest) async throws -> SessionResponse {
      guard
        case .request(let taken, let exchange) = try sessions.receive(try session.seal(request), from: origin)
      else { throw SessionSceneError.unexpected("no request") }
      let response = try #require(await dispatching.answer(taken, in: exchange))
      _ = try session.open(
        try sessions.respond(response, to: exchange, fallback: SessionResponse(status: 500)))
      return response
    }
    for (route, rule) in restricted {
      let response = try await answer(SessionRequest(method: route.method.rawValue, path: path(route.path)))
      guard origin == .relay || rule.use == .never else {
        #expect(response.status == 200, "\(origin) \(rule.operation)")
        continue
      }
      #expect(response.status == 400, "\(origin) \(rule.operation)")
      #expect(
        try JSONDecoder().decode(Problem.self, from: response.body).reason
          == (origin == .relay ? "transport_not_allowed" : "session_not_allowed"),
        "\(origin) \(rule.operation)")
    }
    #expect(try await answer(SessionRequest(method: "GET", path: "/jobs")).status == 200)
  }
  #expect(called.withLock { $0 } == restricted.values.filter { $0.use != .never }.map(\.operation))
  #expect(origins.withLock { $0 } == [.relay, .direct])
  for rule in restricted.values {
    #expect(
      instruments.metrics.value(MetricCatalog.transportRefusalsTotal, ["operation": rule.operation]) == 1,
      "\(rule.operation)")
  }
}

/// A handler the dispatcher runs sees the session's peer as the request's, and a recent frame as evidence of the peer
/// only in a session the direct listener took: in a relayed one, however recent its frame, `recentFrame` is nil
/// (docs/spec/session.md, "Liveness").
@Test(.timeLimit(.minutes(1))) func onlyARecentFrameOfADirectSessionReachesAHandlerAsEvidence() async throws {
  let scene = try SessionScene()
  let handlers = RecordedHandlers()
  let seen = Mutex<[(principal: String?, recentFrame: String?)]>([])
  try handlers.record(
    { _, _, _ in
      seen.withLock { $0.append((RequestPrincipal.current, RequestPrincipal.recentFrame)) }
      return (HTTPResponse(status: .ok), nil)
    }, for: RecordedHandlers.Route(method: .get, path: "/jobs"))
  let roster = scene.roster
  let instruments = sessionInstruments(Logger(label: "test"))
  let sessions = SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: Logger(label: "test"), frameFreshness: JobObjects.heartbeatFreshness, elapsed: { .zero })
  let dispatching = dispatcher(handlers, metrics: instruments.metrics)
  for origin in [RequestOrigin.relay, .direct] {
    let handshake = try scene.initiator()
    let (session, finish) = try handshake.accept(
      try sessions.open(handshake.hello, as: scene.identity, from: origin))
    _ = try sessions.receive(finish, from: origin)
    guard
      case .request(let taken, let exchange) = try sessions.receive(
        try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: origin)
    else { throw SessionSceneError.unexpected("no request") }
    #expect(exchange.recent, "\(origin)")
    let response = try #require(await dispatching.answer(taken, in: exchange))
    #expect(response.status == 200, "\(origin)")
    _ = try session.open(try sessions.respond(response, to: exchange, fallback: SessionResponse(status: 500)))
  }
  let calls = seen.withLock { $0 }
  #expect(calls.map(\.principal) == [Fleet.laptop, Fleet.laptop])
  #expect(calls.map(\.recentFrame) == [nil, Fleet.laptop])
}
