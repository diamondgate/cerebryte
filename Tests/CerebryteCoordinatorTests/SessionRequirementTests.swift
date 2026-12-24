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

@testable import CerebryteCoordinator
@testable import CerebryteQueue

// Sessions are always required (docs/spec/session.md, "Use"): each signed operation but four is refused outside a
// session, from its operation alone, before anything of its body is read; reads are refused for want of a reader. The
// four exceptions, the session operations, enrollment and the health check are answered outside a session.

/// The signed operations answered outside a session as well as inside one: the directory read, and the authority's
/// roster, roster checkpoint and clock reset.
private let answeredOutside: Set<String> = [
  "readDirectory", "publishRoster", "publishRosterCheckpoint", "publishClockReset",
]

/// The signed operations refused outside a session, from their operation alone.
private let refusedOutside: Set<String> = [
  "submitJob", "cancelJob", "claimJob", "startAttempt", "reportAttemptResult", "reportHeartbeat",
  "reportNodeMetrics", "setSchedulingTuning", "publishPrekey",
]

/// The reads, refused outside a session by their handler, for want of a reader.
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

/// `template` with a value for each of its parameters.
private func path(_ template: String) -> String {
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
/// its body is read: a valid signed object, which nothing reads, so no signature of it is checked, nothing of it is
/// recorded against replay and nothing is charged to its signer's budget. Each refusal is counted.
@Test(.timeLimit(.minutes(1)))
func outsideASessionEachSignedOperationThatMustTravelInOneIsRefusedBeforeItsBodyIsRead() async throws {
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
  for (route, rule) in RecordedHandlers.routes
  where SessionRequirement.refusedOutsideSessions.contains(rule.operation) {
    let signed = try object(for: rule.operation, fleet)
    let observed = ObservedBody(signed)
    let concrete = path(route.path)
    let match = try #require(handlers.match(route.method, concrete), "\(concrete)")
    let (response, body) = try await match.handler(
      HTTPRequest(
        method: route.method, scheme: nil, authority: nil, path: concrete,
        headerFields: [.contentType: signedObjectMediaType]),
      observed.body, match.metadata)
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

/// The operations answered outside a session are exactly those decided: the session operations, enrollment, the
/// health check and the four signed exceptions. Every other is refused `session_required` outside one, a signed
/// operation from its route, a read by its handler. What the spec says of each is what the coordinator compiles in
/// (`theCompiledSessionRulesAreTheSpecs`), so an annotation that moved moves this too.
@Test(.timeLimit(.minutes(1))) func theOperationsAnsweredOutsideASessionAreTheDecidedOnes() async throws {
  let routes = RecordedHandlers.routes.values
  #expect(Set(routes.filter { $0.use == .never }.map(\.operation)) == neverInASession)
  #expect(Set(routes.filter { $0.use == .optional }.map(\.operation)) == answeredOutside)
  #expect(Set(routes.filter { $0.use == .required }.map(\.operation)) == refusedOutside.union(reads))
  #expect(SessionRequirement.refusedOutsideSessions == refusedOutside)

  let coordinator = try Coordinator()
  let handlers = RecordedHandlers()
  try coordinator.api().registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  var answered: Set<String> = []
  for (route, rule) in RecordedHandlers.routes {
    let concrete = path(route.path)
    let match = try #require(handlers.match(route.method, concrete), "\(concrete)")
    let isRead = route.method == .get
    let (_, body) = try await match.handler(
      HTTPRequest(
        method: route.method, scheme: nil, authority: nil, path: concrete,
        headerFields: isRead ? [:] : [.contentType: signedObjectMediaType]),
      isRead ? nil : HTTPBody(Data("not a signed object".utf8)), match.metadata)
    let bytes = try await Data(collecting: body ?? HTTPBody(), upTo: 1 << 20)
    let reason = (try? JSONDecoder().decode(Problem.self, from: bytes))?.reason
    if reason != "session_required" { answered.insert(rule.operation) }
  }
  #expect(answered == neverInASession.union(answeredOutside))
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
    let successor = try scene.successor { $0.minimumEngineVersion = "0.1.2" }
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
