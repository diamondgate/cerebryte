import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// Sessions served by the coordinator (docs/spec/session.md, "Use"; docs/spec/job-queue.md): the handshake and the
// frames over the API, each request a frame carries answered by its own operation for the session's peer.

let sessionFrameMediaType = "application/vnd.cerebryte.session-frame"

/// A coordinator enrolled as ``SessionScene/coordinatorID``: the genesis roster and the one binding it to the
/// coordinator role published, and its id pinned.
struct ServedScene {
  let coordinator: Coordinator
  var fleet: Fleet { coordinator.fleet }

  /// - Parameters:
  ///   - sleeper: what a claim waits on.
  ///   - notices: where the queue's notices go.
  init(
    sleeper: any Clock<Duration> = ManualSleepClock(),
    notices: @escaping @Sendable (QueueNotice) -> Void = { _ in }
  ) async throws {
    coordinator = try Coordinator(published: false, sleeper: sleeper, notices: notices)
    let fleet = coordinator.fleet
    _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
    _ = try await coordinator.queue.publishRoster(try SessionScene.routing(fleet).encoded)
    let pinning = try await coordinator.queue.pinCoordinatorIdentity(
      nodeID: SessionScene.coordinatorID, publicKey: fleet.key(SessionScene.coordinatorID).publicKey,
      requestID: UUID())
    guard case .pinned = pinning else { throw SessionSceneError.unexpected("not pinned") }
  }

  func application(
    log: CapturedLog? = nil, sessionSettings: SessionSettings = SessionSettings(),
    key: (any CompositeSigningKey)? = nil
  ) throws -> some ApplicationProtocol {
    let key = key ?? fleet.key(SessionScene.coordinatorID)
    return try coordinator.application(log: log, sessionSettings: sessionSettings, responderKey: { _ in key })
  }

  var held: RosterHolder.Trust {
    get throws {
      guard let held = coordinator.queue.heldRoster else { throw SessionSceneError.noRoster }
      return held
    }
  }

  func initiator(
    as id: String = Fleet.laptop, to responder: String = SessionScene.coordinatorID,
    for service: ResponderService = .coordinator
  ) throws -> SessionInitiator {
    let trust = try held
    return try SessionInitiator(
      identity: SessionIdentity(id: id, key: fleet.key(id)), responder: responder, service: service,
      roster: trust.roster, highestEpochSeen: trust.highestEpochSeen, clock: fleet.clock)
  }

  /// The successor of the roster held, with `change` applied, signed to publish.
  func successor(_ change: (inout RosterDocument) -> Void) throws -> Data {
    try fleet.successor(of: try held.roster, change).encoded
  }

  func setting(_ id: String, to status: IdentityStatus) throws -> Data {
    try successor { document in
      for index in document.identities.indices where document.identities[index].id == id {
        document.identities[index].status = status
      }
    }
  }
}

extension TestClientProtocol {
  /// A whole handshake through the API.
  func openSession(_ handshake: SessionInitiator) async throws -> InitiatorSession {
    let accepted = try await post("/sessions", handshake.hello)
    guard accepted.status == .ok else { throw SessionSceneError.unexpected("hello: \(accepted.status)") }
    let (session, finish) = try handshake.accept(Data(buffer: accepted.body))
    let finished = try await post("/sessions/frames", finish, mediaType: sessionFrameMediaType)
    guard finished.status == .noContent else {
      throw SessionSceneError.unexpected("finish: \(finished.status)")
    }
    return session
  }

  /// One request through `session`: the response, or nil when the coordinator closed the session instead.
  func send(_ request: SessionRequest, in session: InitiatorSession) async throws
    -> SessionResponse?
  {
    let answer = try await post(
      "/sessions/frames", try session.seal(request), mediaType: sessionFrameMediaType)
    guard answer.status == .ok else { throw SessionSceneError.unexpected("frame: \(answer.status)") }
    switch try session.open(Data(buffer: answer.body)) {
    case .response(let response): return response
    case .closed: return nil
    }
  }

  func read(_ path: String, in session: InitiatorSession) async throws -> SessionResponse? {
    try await send(SessionRequest(method: "GET", path: path), in: session)
  }
}

extension SessionResponse {
  fileprivate var reason: String? { (try? JSONDecoder().decode(Problem.self, from: body))?.reason }

  fileprivate func json<T: Decodable>(_ type: T.Type = T.self) throws -> T {
    try JSONDecoder().decode(T.self, from: body)
  }
}

/// A signed object as a session's request carries it.
func signed(_ method: String, _ path: String, _ object: Data) -> SessionRequest {
  SessionRequest(method: method, path: path, contentType: signedObjectMediaType, body: object)
}

/// Until the coordinator holds an identity to answer as, every session operation is unavailable, and says when to
/// ask again.
@Test(.timeLimit(.minutes(1)))
func sessionOperationsAreUnavailableBeforeTheCoordinatorEnrolls() async throws {
  let coordinator = try Coordinator()
  let key = coordinator.fleet.key(SessionScene.coordinatorID)
  try await coordinator.application(responderKey: { _ in key }).test(.router) { client in
    let responses = [
      try await client.execute(uri: "/sessions/responder", method: .get),
      try await client.post("/sessions", Data("hello".utf8)),
      try await client.post("/sessions/frames", Data("frame".utf8), mediaType: sessionFrameMediaType),
    ]
    for response in responses {
      #expect(response.status == .serviceUnavailable)
      #expect(response.problem?.reason == "session_unavailable")
      #expect(response.headers[.retryAfter] == "5")
    }
  }
  #expect(coordinator.queue.metrics.series(MetricCatalog.handshakesTotal) == [["result": "refused"]: 1])
}

@Test(.timeLimit(.minutes(1))) func onceEnrolledTheCoordinatorNamesItselfAsTheResponder() async throws {
  let scene = try await ServedScene()
  try await scene.application().test(.router) { client in
    let response = try await client.execute(uri: "/sessions/responder", method: .get)
    #expect(response.status == .ok)
    struct Responder: Decodable, Equatable {
      let responder: String
      let suite: Int64
    }
    #expect(try response.json(Responder.self) == Responder(responder: SessionScene.coordinatorID, suite: 1))
  }
}

/// A key that is not the one pinned, or a pinned identity the roster no longer lists as current, answers no session.
@Test(.timeLimit(.minutes(1))) func noSessionIsAnsweredUnderAKeyNotPinnedOrAnIdentityNotCurrent() async throws
{
  let scene = try await ServedScene()
  let log = CapturedLog()
  try await scene.application(log: log, key: scene.fleet.key(Fleet.mac)).test(.router) { client in
    let response = try await client.post("/sessions", try scene.initiator().hello)
    #expect(response.status == .serviceUnavailable)
    #expect(response.problem?.reason == "session_unavailable")
  }
  try await scene.application(log: log).test(.router) { client in
    #expect(
      try await client.put("/roster", try scene.setting(SessionScene.coordinatorID, to: .suspended)).status
        == .ok)
    let response = try await client.post("/sessions", try scene.initiator().hello)
    #expect(response.status == .serviceUnavailable)
  }
  #expect(
    log.lines("session_refused").map { $0["reason"]?.description } == ["key_unusable", "identity_not_active"])
  // Each hello is counted refused, though the table never saw it.
  #expect(scene.coordinator.queue.metrics.series(MetricCatalog.handshakesTotal) == [["result": "refused"]: 2])
}

/// Reads answer inside a session, for its peer: its own jobs only, and only what its grants allow.
@Test(.timeLimit(.minutes(1))) func readsAnswerInsideASessionForItsPeerOnly() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let log = CapturedLog()
  try await scene.application(log: log).test(.router) { client in
    let (mine, theirs) = try await inSession {
      (
        try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self),
        try await client.post("/jobs", try fleet.jobSpec(by: Fleet.agent)).json(JobBody.self)
      )
    }
    let laptop = try await client.openSession(try scene.initiator())
    let agent = try await client.openSession(try scene.initiator(as: Fleet.agent))

    struct Page: Decodable { let jobs: [JobBody] }
    let listed = try #require(try await client.read("/jobs", in: laptop))
    #expect(listed.status == 200)
    #expect(try listed.json(Page.self).jobs.map(\.job_id) == [mine.job_id])
    let agentsListing = try #require(try await client.read("/jobs?limit=10", in: agent))
    #expect(try agentsListing.json(Page.self).jobs.map(\.job_id) == [theirs.job_id])
    let own = try #require(try await client.read("/jobs/\(mine.job_id)", in: laptop))
    #expect(own.status == 200)
    #expect(own.contentType == "application/json; charset=utf-8")
    #expect(try own.json(JobBody.self).submitter == Fleet.laptop)
    let other = try #require(try await client.read("/jobs/\(theirs.job_id)", in: laptop))
    #expect(other.status == 404)
    #expect(other.reason == "not_found")

    // The laptop holds policy.read; the agent's role does not.
    #expect(try await client.read("/scheduling/tuning", in: laptop)?.status == 200)
    let denied = try #require(try await client.read("/scheduling/tuning", in: agent))
    #expect(denied.status == 403)
    #expect(denied.reason == "permission_not_granted")
    let badLimit = try #require(try await client.read("/jobs?limit=0", in: laptop))
    #expect(badLimit.status == 400)

    // Each read is logged with its session; each grant decision is counted.
    let reads = log.lines("session_read")
    #expect(
      reads.map { [$0["operation"], $0["status"], $0["reason"]].map { $0?.description ?? "-" } } == [
        ["listJobs", "200", "-"], ["listJobs", "200", "-"], ["getJob", "200", "-"],
        ["getJob", "404", "not_found"], ["getSchedulingTuning", "200", "-"],
        ["getSchedulingTuning", "403", "permission_not_granted"], ["listJobs", "400", "invalid_query"],
      ])
    #expect(reads.first?["session_id"]?.description == laptop.sessionID.description)
    #expect(reads.first?["peer"]?.description == Fleet.laptop)
    #expect(reads[1]["session_id"]?.description == agent.sessionID.description)
    #expect(
      scene.coordinator.queue.metrics.series(MetricCatalog.authzDecisionsTotal) == [
        decision("jobs.status.read", "allowed", "none"): 3,
        decision("policy.read", "allowed", "none"): 1,
        decision("policy.read", "denied", "permission_not_granted"): 1,
      ])
  }
}

/// The metrics answer only inside a session, for a peer holding `metrics.read`: the registry as JSON or as text. Each
/// read in a session is counted, those refused too; one outside a session is counted as refused for want of one.
@Test(.timeLimit(.minutes(1))) func theMetricsAreReadInsideASessionWithMetricsRead() async throws {
  let scene = try await ServedScene()
  try await scene.application().test(.router) { client in
    // Outside a session nothing is answered but session_required, whatever a scraper would send.
    let bearer = "Bearer " + String(repeating: "0", count: 64)
    for path in ["/metrics", "/metrics/text"] {
      let outside = try await client.execute(uri: path, method: .get, headers: [.authorization: bearer])
      #expect(outside.status == .unauthorized)
      #expect(outside.problem?.reason == "session_required")
    }
    let laptop = try await client.openSession(try scene.initiator())
    let agent = try await client.openSession(try scene.initiator(as: Fleet.agent))

    let json = try #require(try await client.read("/metrics", in: laptop))
    #expect(json.status == 200)
    #expect(json.contentType == "application/json; charset=utf-8")
    let snapshot = try json.json(MetricsSnapshot.self)
    #expect(snapshot.process.role == .coordinator)
    let handshakes = try #require(snapshot.families.first { $0.name == "cerebryte_handshakes_total" })
    #expect(handshakes.samples == [MetricsSnapshot.Sample(labels: ["result": "opened"], value: 2)])

    let text = try #require(try await client.read("/metrics/text", in: laptop))
    #expect(text.status == 200)
    #expect(text.contentType?.hasPrefix("text/plain") == true)
    let lines = String(decoding: text.body, as: UTF8.self).split(separator: "\n")
    #expect(lines.contains("# TYPE cerebryte_handshakes_total counter"))
    #expect(lines.contains("cerebryte_handshakes_total{result=\"opened\"} 2"))

    for path in ["/metrics", "/metrics/text"] {
      let denied = try #require(try await client.read(path, in: agent))
      #expect(denied.status == 403)
      #expect(denied.reason == "permission_not_granted")
    }
    func read(_ operation: String, _ result: String) -> [String: String] {
      ["operation": operation, "result": result]
    }
    #expect(
      scene.coordinator.queue.metrics.series(MetricCatalog.metricsReadsTotal) == [
        read("getMetrics", "accepted"): 1, read("getMetricsText", "accepted"): 1,
        read("getMetrics", "refused"): 1, read("getMetricsText", "refused"): 1,
      ])
    // A read outside a session is refused from its operation, as no read: it is counted as needing a session.
    #expect(
      scene.coordinator.queue.metrics.series(MetricCatalog.sessionRequiredTotal) == [
        ["operation": "getMetrics"]: 1, ["operation": "getMetricsText"]: 1,
      ])
  }
}

/// A metrics read is collected at what the coordinator's clock reads, as a scrape is, not at its guarded time: one
/// holding at its mark still says when it read its metrics.
@Test(.timeLimit(.minutes(1))) func aMetricsReadIsCollectedAtWhatTheClockReads() async throws {
  let scene = try await ServedScene()
  let clock = scene.fleet.clock
  clock.advance(by: 4)
  _ = scene.coordinator.clockGuard.status
  clock.advance(by: -4)
  #expect(scene.coordinator.clockGuard.status.state == .holding)
  try await scene.application().test(.router) { client in
    let laptop = try await client.openSession(try scene.initiator())
    let json = try #require(try await client.read("/metrics", in: laptop))
    #expect(try json.json(MetricsSnapshot.self).process.collectedAt == clock.now().timeIntervalSince1970)
  }
}

/// A node's report is read inside a session only, by a peer holding `metrics.read`: as the node signed it, for the
/// client to verify. The reports held are listed in the JSON and carried in the text. Each read is counted: in a session
/// as a read, outside one as refused for want of one.
@Test(.timeLimit(.minutes(1))) func aNodesReportIsReadAsSignedInsideASession() async throws {
  let scene = try await ServedScene()
  let report = try scene.fleet.nodeMetrics(
    sequence: 2, samples: [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)])
  try await scene.coordinator.queue.reportNodeMetrics(report)
  try await scene.application().test(.router) { client in
    let outside = try await client.execute(uri: "/nodes/\(Fleet.mac)/metrics-report", method: .get)
    #expect(outside.status == .unauthorized)
    #expect(outside.problem?.reason == "session_required")
    let laptop = try await client.openSession(try scene.initiator())
    let agent = try await client.openSession(try scene.initiator(as: Fleet.agent))

    let served = try #require(try await client.read("/nodes/\(Fleet.mac)/metrics-report", in: laptop))
    #expect(served.status == 200)
    #expect(served.contentType == "application/vnd.cerebryte.signed-object")
    #expect(served.body == report)
    let none = try #require(try await client.read("/nodes/\(Fleet.otherMac)/metrics-report", in: laptop))
    #expect(none.status == 404)
    #expect(none.reason == "not_found")
    let denied = try #require(try await client.read("/nodes/\(Fleet.mac)/metrics-report", in: agent))
    #expect(denied.status == 403)
    #expect(denied.reason == "permission_not_granted")

    let json = try #require(try await client.read("/metrics", in: laptop))
    let node = try #require(try json.json(MetricsSnapshot.self).nodes?.first)
    #expect(node.nodeID == Fleet.mac)
    #expect(node.sequence == 2)
    #expect(node.stale == false)
    let text = try #require(try await client.read("/metrics/text", in: laptop))
    #expect(
      String(decoding: text.body, as: UTF8.self).contains(
        "cerebryte_worker_attempts_running{node=\"mac-1\"} 1"))
    #expect(
      scene.coordinator.queue.metrics.series(MetricCatalog.metricsReadsTotal) == [
        ["operation": "getNodeMetricsReport", "result": "accepted"]: 1,
        ["operation": "getNodeMetricsReport", "result": "refused"]: 2,
        ["operation": "getMetrics", "result": "accepted"]: 1,
        ["operation": "getMetricsText", "result": "accepted"]: 1,
      ])
    #expect(
      scene.coordinator.queue.metrics.value(
        MetricCatalog.sessionRequiredTotal, ["operation": "getNodeMetricsReport"]) == 1)
  }
}

private func decision(_ permission: String, _ result: String, _ reason: String) -> [String: String] {
  ["verifier": "coordinator", "permission": permission, "result": result, "reason": reason]
}

/// A signed request inside a session is checked on its own signature, as in its signer's own session: the session's
/// peer adds nothing to it.
@Test(.timeLimit(.minutes(1))) func aSignedRequestInsideASessionIsCheckedOnItsOwnSignature() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  try await scene.application().test(.router) { client in
    let laptop = try await client.openSession(try scene.initiator())
    let agent = try await client.openSession(try scene.initiator(as: Fleet.agent))
    // The agent's job, carried in the laptop's session, is the agent's.
    let submitted = try #require(
      try await client.send(signed("POST", "/jobs", try fleet.jobSpec(by: Fleet.agent)), in: laptop))
    #expect(submitted.status == 201)
    let job = try submitted.json(JobBody.self)
    #expect(job.submitter == Fleet.agent)
    // The laptop cannot cancel it by carrying the agent's job in its session; the laptop's own cancel is refused in
    // the agent's session as in the laptop's.
    let cancel = try fleet.cancel(job.job_id)
    let carried = try #require(
      try await client.send(signed("POST", "/jobs/\(job.job_id)/cancel", cancel), in: laptop))
    let own = try #require(
      try await client.send(
        signed("POST", "/jobs/\(job.job_id)/cancel", try fleet.cancel(job.job_id)), in: agent))
    #expect(carried.status == 404)
    #expect(carried.status == own.status)
    #expect(carried.body == own.body)
    var forged = try fleet.jobSpec()
    forged[forged.count - 1] ^= 1
    let refused = try #require(try await client.send(signed("POST", "/jobs", forged), in: laptop))
    let refusedInAgents = try #require(try await client.send(signed("POST", "/jobs", forged), in: agent))
    #expect(refused.status == refusedInAgents.status)
    #expect(refused.reason == refusedInAgents.reason)
    #expect(refused.reason == "invalid_signature")
  }
}

/// Inside a session, the operations that never travel in one are refused at once; a path the API does not have is not
/// found. The session goes on.
@Test(.timeLimit(.minutes(1))) func operationsThatNeverTravelInASessionAreRefusedInsideOne() async throws {
  let scene = try await ServedScene()
  try await scene.application().test(.router) { client in
    let session = try await client.openSession(try scene.initiator())
    let refused = [
      SessionRequest(method: "GET", path: "/health"),
      SessionRequest(method: "GET", path: "/enrollment/authority"),
      SessionRequest(method: "GET", path: "/sessions/responder"),
      signed("POST", "/sessions", try scene.initiator().hello),
    ]
    for request in refused {
      let response = try #require(try await client.send(request, in: session))
      #expect(response.status == 400, "\(request.path)")
      #expect(response.reason == "session_not_allowed", "\(request.path)")
    }
    let unknown = try #require(try await client.read("/nowhere", in: session))
    #expect(unknown.status == 404)
    #expect(unknown.reason == "not_found")
    #expect(try await client.read("/jobs", in: session)?.status == 200)
  }
}

/// A roster that suspends the peer ends its session as it is adopted; the peer then opens none.
@Test(.timeLimit(.minutes(1))) func suspendingThePeerEndsItsSessionAtAdoption() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  try await scene.application(log: log).test(.router) { client in
    let session = try await client.openSession(try scene.initiator())
    #expect(try await client.put("/roster", try scene.setting(Fleet.laptop, to: .suspended)).status == .ok)
    #expect(log.closeReasons == ["roster_entry_changed"])
    let frame = try await client.post(
      "/sessions/frames", try session.seal(SessionRequest(method: "GET", path: "/jobs")),
      mediaType: sessionFrameMediaType)
    #expect(frame.status == .unauthorized)
    #expect(frame.problem?.reason == "session_unknown")
    let hello = try await client.post("/sessions", try scene.initiator().hello)
    #expect(hello.status == .forbidden)
    #expect(hello.problem?.reason == "signer_not_active")
  }
}

/// A hello for the model service is addressed to the roster id it names: one to the coordinator's own is refused
/// `wrong_audience`, as the coordinator answers its own sessions only as `coordinator`, and one to a node that does
/// not serve is refused `responder_not_serving`.
@Test(.timeLimit(.minutes(1))) func aRoutedHelloIsRefusedUnlessItsResponderServes() async throws {
  let scene = try await ServedScene()
  try await scene.application().test(.router) { client in
    for (responder, reason) in [
      (SessionScene.coordinatorID, "wrong_audience"), (Fleet.linux, "responder_not_serving"),
    ] {
      let hello = try await client.post("/sessions", try scene.initiator(to: responder, for: .model).hello)
      #expect(hello.status == .forbidden)
      #expect(hello.problem?.reason == reason)
    }
  }
}

/// A restart ends every session, and the hellos it took stay spent.
@Test(.timeLimit(.minutes(1))) func aRestartEndsEverySessionAndKeepsItsHellosSpent() async throws {
  let scene = try await ServedScene()
  let handshake = try scene.initiator()
  let session = try await scene.application().test(.router) { client in
    let session = try await client.openSession(handshake)
    let replayed = try await client.post("/sessions", handshake.hello)
    #expect(replayed.status == .conflict)
    #expect(replayed.problem?.reason == "replayed")
    return session
  }
  try await scene.application().test(.router) { client in
    let frame = try await client.post(
      "/sessions/frames", try session.seal(SessionRequest(method: "GET", path: "/jobs")),
      mediaType: sessionFrameMediaType)
    #expect(frame.status == .unauthorized)
    #expect(frame.problem?.reason == "session_unknown")
    let replayed = try await client.post("/sessions", handshake.hello)
    #expect(replayed.status == .conflict)
    #expect(replayed.problem?.reason == "replayed")
    _ = try await client.openSession(try scene.initiator())
  }
}

/// Stopping the coordinator ends each session it holds, pending or open, and logs it.
@Test(.timeLimit(.minutes(1))) func stoppingTheCoordinatorEndsEverySession() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  try await scene.application(log: log).test(.router) { client in
    _ = try await client.openSession(try scene.initiator())
    #expect(try await client.post("/sessions", try scene.initiator(as: Fleet.agent).hello).status == .ok)
    #expect(log.closeReasons.isEmpty)
  }
  #expect(log.closeReasons == ["shutdown", "shutdown"])
  #expect(
    Set(log.lines("session_closed").compactMap { $0["peer"]?.description }) == [Fleet.laptop, Fleet.agent])
}

@Test(.timeLimit(.minutes(1))) func framesAndHellosAreRefusedWithTheirReasons() async throws {
  let scene = try await ServedScene()
  var settings = SessionSettings()
  settings.pending = 8
  // Above the pending limit, so the laptop's own limit evicts none of its pending sessions.
  settings.perIdentity = 16
  try await scene.application(sessionSettings: settings).test(.router) { client in
    let malformed = try await client.post(
      "/sessions/frames", Data([0, 1, 2]), mediaType: sessionFrameMediaType)
    #expect(malformed.status == .badRequest)
    #expect(malformed.problem?.reason == "frame_refused")
    let otherMediaType = try await client.post("/sessions/frames", Data([0, 1, 2]))
    #expect(otherMediaType.status == .unsupportedMediaType)
    let session = try await client.openSession(try scene.initiator())
    var altered = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
    altered[altered.count - 1] ^= 1
    let rejected = try await client.post("/sessions/frames", altered, mediaType: sessionFrameMediaType)
    #expect(rejected.status == .badRequest)
    #expect(rejected.problem?.reason == "frame_refused")

    let junk = try await client.post("/sessions", Data("hello".utf8))
    #expect(junk.status == .badRequest)
    #expect(junk.problem?.reason == "malformed")
    for _ in 0..<8 { #expect(try await client.post("/sessions", try scene.initiator().hello).status == .ok) }
    let full = try await client.post("/sessions", try scene.initiator().hello)
    #expect(full.status == .serviceUnavailable)
    #expect(full.problem?.reason == "session_capacity")
    #expect(full.headers[.retryAfter] == "5")
  }
}

/// Every frame refused before it opened is answered with one reason, so a caller who has seen only a session id learns
/// nothing of the session's state, such as whether a request is in flight or how many frames it carried. Only the peer
/// can seal a frame that opens, so one refused after it opened keeps its own reason.
@Test(.timeLimit(.minutes(1))) func aFrameRefusedBeforeItOpenedIsAnsweredWithOneReason() {
  let opened: Set<FrameRejection> = [.invalidPadding, .invalidMessage]
  for rejection in FrameRejection.allCases {
    let problem = APIProblem(SessionRefusal.frame(rejection))
    #expect(problem.reason == (opened.contains(rejection) ? rejection.rawValue : "frame_refused"))
    #expect(problem.status == 400)
  }
}

/// Each session setting not at its default is logged as the application is made.
@Test(.timeLimit(.minutes(1))) func changedSessionSettingsAreLogged() throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  var settings = SessionSettings()
  settings.idleSeconds = 600
  settings.total = 32
  _ = try coordinator.application(log: log, sessionSettings: settings)
  #expect(
    log.lines("coordinator_setting_changed").map { $0["setting"]?.description }
      == ["session_idle_seconds", "sessions_total"])
  #expect(log.lines("coordinator_setting_changed").first?["value"]?.description == "600")
  #expect(log.lines("coordinator_setting_changed").first?["default"]?.description == "3600")
}

/// A session setting outside its range is refused as the application is made, naming the setting and its range, so
/// no store is ever built with one.
@Test(.timeLimit(.minutes(1)), arguments: SessionSettings.settings)
func anApplicationWithASessionSettingOutOfRangeIsNotMade(setting: SessionSettings.Setting) throws {
  let coordinator = try Coordinator()
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    var settings = SessionSettings()
    settings[keyPath: setting.keyPath] = value
    #expect {
      _ = try coordinator.application(sessionSettings: settings)
    } throws: { error in
      (error as? SessionSettings.OutOfRange).map(String.init(describing:))
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

/// A frame of no session held is refused once its header has arrived, without the rest of it being read.
@Test(.timeLimit(.minutes(1))) func aFrameOfNoSessionHeldIsRefusedFromItsHeader() async throws {
  let scene = try await ServedScene()
  let elsewhere = try SessionScene()
  let roster = elsewhere.roster
  let instruments = sessionInstruments(Logger(label: "test"))
  let otherStore = SessionStore(
    settings: SessionSettings(), clock: elsewhere.clock, signingClock: elsewhere.clock,
    roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: Logger(label: "test"), frameFreshness: JobObjects.heartbeatFreshness)
  let handshake = try elsewhere.initiator()
  let (session, finish) = try handshake.accept(
    try otherStore.open(handshake.hello, as: elsewhere.identity, from: .direct))
  _ = try otherStore.receive(finish, from: .direct)
  let frame = try session.seal(SessionRequest(method: "GET", path: "/jobs"))
  // The header, then a failure: a handler that read on would answer body_unreadable.
  let (stream, continuation) = AsyncThrowingStream<ArraySlice<UInt8>, any Error>.makeStream()
  continuation.yield(ArraySlice(frame.prefix(Frame.headerCount)))
  continuation.finish(throwing: CancellationError())
  let key = scene.fleet.key(SessionScene.coordinatorID)
  let queue = scene.coordinator.queue
  let sessions = SessionService(
    store: SessionStore(
      settings: SessionSettings(), clock: scene.fleet.clock, signingClock: scene.fleet.clock,
      roster: { queue.heldRoster },
      replayStore: queue.replayStore, metrics: queue.metrics,
      alerts: alertSink(Logger(label: "test"), metrics: queue.metrics), logger: Logger(label: "test"),
      frameFreshness: JobObjects.heartbeatFreshness),
    responder: ResponderIdentity(
      queue: queue, loadKey: { _ in key }, clock: scene.fleet.clock, logger: Logger(label: "test"),
      failureLogWindow: SessionSettings().refusalAlertWindowSeconds),
    handlers: RecordedHandlers(),
    logger: Logger(label: "test"))
  let api = CoordinatorAPI(
    queue: queue, clock: testClock(scene.coordinator.clockGuard), sessions: sessions,
    limits: scene.coordinator.limits(), logger: Logger(label: "test"))
  let output = try await RequestOrigin.$current.withValue(.direct) {
    try await api.exchangeSessionFrame(
      .init(
        body: .application_vnd_period_cerebryte_period_session_hyphen_frame(
          HTTPBody(stream, length: .unknown, iterationBehavior: .single))))
  }
  guard case .default(let status, let problem) = output, case .json(let body) = problem.body else {
    throw SessionSceneError.unexpected("\(output)")
  }
  #expect(status == 401)
  #expect(body.reason == "session_unknown")
}

/// Before the coordinator is enrolled, the pin is looked for at most once a second, so asking for sessions costs a
/// caller who is not enrolled nothing of the store's; once found, it is kept.
@Test(.timeLimit(.minutes(1))) func thePinIsLookedForAtMostOnceASecondUntilFound() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  _ = try await coordinator.queue.publishRoster(try SessionScene.routing(fleet).encoded)
  let key = fleet.key(SessionScene.coordinatorID)
  let responder = ResponderIdentity(
    queue: coordinator.queue, loadKey: { _ in key }, clock: fleet.clock, logger: Logger(label: "test"),
    failureLogWindow: SessionSettings().refusalAlertWindowSeconds)
  await #expect(throws: SessionUnavailable(reason: "not_enrolled")) { try await responder.current() }
  _ = try await coordinator.queue.pinCoordinatorIdentity(
    nodeID: SessionScene.coordinatorID, publicKey: key.publicKey, requestID: UUID())
  await #expect(throws: SessionUnavailable(reason: "not_enrolled")) { try await responder.current() }
  fleet.clock.advance(by: 1)
  #expect(try await responder.current().id == SessionScene.coordinatorID)
}

/// A key that cannot sign as the pinned identity is loaded once, not at every request: it stays unusable until the
/// coordinator restarts.
@Test(.timeLimit(.minutes(1))) func anUnusableKeyIsLoadedOnce() async throws {
  let scene = try await ServedScene()
  let loads = Mutex(0)
  let wrong = scene.fleet.key(Fleet.mac)
  let responder = ResponderIdentity(
    queue: scene.coordinator.queue,
    loadKey: { _ in
      loads.withLock { $0 += 1 }
      return wrong
    }, clock: scene.fleet.clock, logger: Logger(label: "test"),
    failureLogWindow: SessionSettings().refusalAlertWindowSeconds)
  for _ in 0..<3 {
    await #expect(throws: SessionUnavailable(reason: "key_unusable")) { try await responder.current() }
  }
  scene.fleet.clock.advance(by: 60)
  await #expect(throws: SessionUnavailable(reason: "key_unusable")) { try await responder.current() }
  #expect(loads.withLock { $0 } == 1)
}

/// Hellos to a coordinator that cannot answer sessions are logged once per window, not once each.
@Test(.timeLimit(.minutes(1))) func hellosToACoordinatorNotEnrolledAreLoggedOncePerWindow() async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let key = coordinator.fleet.key(SessionScene.coordinatorID)
  try await coordinator.application(log: log, responderKey: { _ in key }).test(.router) { client in
    for _ in 0..<5 {
      let response = try await client.post("/sessions", Data("hello".utf8))
      #expect(response.status == .serviceUnavailable)
    }
  }
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["not_enrolled"])
  #expect(log.lines("session_refused").first?["suppressed"]?.description == "0")
}

/// A roster carried in a session that changes its own peer's entry is adopted, and ends the session before its answer
/// is sealed: the answer is the session's refusal, so nothing more travels in a session that has ended.
@Test(.timeLimit(.minutes(1))) func aRosterThatEndsItsOwnSessionIsAdoptedAndAnsweredClosed() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  try await scene.application(log: log).test(.router) { client in
    let session = try await client.openSession(try scene.initiator())
    let before = try scene.held.roster.rosterVersion
    let suspending = try scene.setting(Fleet.laptop, to: .suspended)
    let answer = try await client.post(
      "/sessions/frames", try session.seal(signed("PUT", "/roster", suspending)),
      mediaType: sessionFrameMediaType)
    #expect(answer.status == .unauthorized)
    #expect(answer.problem?.reason == "session_unknown")
    #expect(try scene.held.roster.rosterVersion == before + 1)
    #expect(log.closeReasons == ["roster_entry_changed"])
  }
}
