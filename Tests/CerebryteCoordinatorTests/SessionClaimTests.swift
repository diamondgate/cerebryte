import CerebryteJobs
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
@testable import CerebryteSessionServer

// A claim, which travels in a session only (docs/spec/session.md, "Use"): it waits for work, and a claim whose
// connection closes is withdrawn; its session, left with a request that has no response, ends. Every other request a
// frame carries runs to completion whether or not its connection stays open.

/// A claim in a session waits for work and is answered in the session with its offer. The sleeper
/// never moves, so only the job submitted meanwhile ends the wait.
@Test(.timeLimit(.minutes(1))) func aClaimInASessionWaitsAndIsAnsweredWithAnOffer() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  try await scene.application().test(.router) { client in
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(
      try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: session)?.status
        == 200)
    await scene.coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let claim = try fleet.claim(waitSeconds: 20)
    let claimed = Task { try await client.send(signed("POST", "/attempts/claim", claim), in: session) }
    try await eventually { await scene.coordinator.queue.waitingClaims == 1 }
    let submitted = try await inSession { try await client.post("/jobs", try fleet.jobSpec()) }.json(
      JobBody.self)
    let response = try #require(try await value(of: claimed))
    #expect(response.status == 200)
    #expect(try JSONDecoder().decode(AssignmentBody.self, from: response.body).job_id == submitted.job_id)
  }
}

/// Only reads are logged as `session_read`: a heartbeat and a claim in a session, signed requests, write none, while a
/// read in the same session does.
@Test(.timeLimit(.minutes(1))) func signedRequestsInASessionAreNotLoggedAsReads() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let log = CapturedLog()
  try await scene.application(log: log).test(.router) { client in
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(
      try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: session)?.status
        == 200)
    await scene.coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let claimed = try await client.send(signed("POST", "/attempts/claim", try fleet.claim()), in: session)
    #expect(claimed?.status == 204)
    #expect(try await client.read("/jobs", in: session) != nil)
  }
  #expect(log.lines("session_read").map { $0["operation"]?.description } == ["listJobs"])
}

/// The answer to a frame carrying a claim says the connection closes with it, since watching the connection for the
/// claim reads it on past the request: a client sends its next frame on a new one. The answer to any other frame
/// keeps its connection.
@Test(.timeLimit(.minutes(1))) func theAnswerToAClaimInASessionClosesItsConnection() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let key = fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(.init(port: 0), responderKey: { _ in key }).test(.live) { client in
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(
      try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: session)?.status
        == 200)
    await scene.coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let submitted = try await client.post(
      "/sessions/frames", try session.seal(signed("POST", "/jobs", try fleet.jobSpec())),
      mediaType: sessionFrameMediaType)
    #expect(submitted.status == .ok)
    #expect(submitted.headers[.connection] == nil)
    _ = try session.open(Data(buffer: submitted.body))
    let claimant = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    claimant.connect()
    let claimed = try await claimant.post(
      "/sessions/frames", headers: [.contentType: sessionFrameMediaType],
      body: ByteBuffer(bytes: try session.seal(signed("POST", "/attempts/claim", try fleet.claim()))))
    #expect(claimed.status == .ok)
    #expect(claimed.headers[.connection] == "close")
    guard case .response(let response) = try session.open(Data(buffer: try #require(claimed.body))) else {
      throw SessionSceneError.unexpected("closed")
    }
    #expect(response.status == 200)
    try await claimant.shutdown()
  }
}

/// A claim in a session whose connection closes is withdrawn at once and never offered a job.
/// The claim has no response, so its session ends, `exchange_abandoned`, and a frame naming it is refused: the peer
/// opens a new one, at any path the router takes for the frames'. The sleeper never moves, so only the disconnect can
/// end the wait.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["/sessions/frames", "/sessions/frames/", "//sessions/frames", "/sessions//frames"])
func closingTheConnectionWithdrawsAClaimInASessionAndEndsTheSession(path: String) async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  let log = CapturedLog()
  let key = fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(.init(port: 0), log: log, responderKey: { _ in key }).test(.live) {
    client in
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(
      try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: session)?.status
        == 200)
    let frame = try session.seal(signed("POST", "/attempts/claim", try fleet.claim(waitSeconds: 20)))
    let claimant = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    claimant.connect()
    let answer = Task {
      try await claimant.post(
        path, headers: [.contentType: sessionFrameMediaType], body: ByteBuffer(bytes: frame))
    }
    try await eventually { await queue.waitingClaims == 1 }

    try await claimant.shutdown()
    answer.cancel()
    try await eventually { await queue.waitingClaims == 0 }
    try await eventually { log.closeReasons == ["exchange_abandoned"] }

    guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .queued)
    let closing = try await client.post(
      "/sessions/frames", try #require(session.close()), mediaType: sessionFrameMediaType)
    #expect(closing.status == .unauthorized)
    #expect(closing.problem?.reason == "session_unknown")
  }
}

/// Counts the frames the router has answered, once their handler has returned.
private final class Answered: Sendable {
  private let count = Mutex(0)
  var value: Int { count.withLock { $0 } }
  func add() { count.withLock { $0 += 1 } }
}

private struct CountingMiddleware<Context: RequestContext>: RouterMiddleware {
  let answered: Answered

  func handle(
    _ request: Request, context: Context, next: (Request, Context) async throws -> Response
  ) async throws -> Response {
    defer { if request.uri.path == "/sessions/frames" { answered.add() } }
    return try await next(request, context)
  }
}

/// The coordinator's sessions served as the application serves them, over a store and handlers the test holds:
/// the frames watched as the application watches them, and counted in `answered` when given.
private struct SessionsServed {
  let store: SessionStore
  /// Held here: the API holds it weakly.
  let sessions: SessionService
  let handlers: RecordedHandlers
  let router: Router<BasicRequestContext>
  let log = CapturedLog()

  init(
    _ scene: ServedScene, settings: SessionSettings = SessionSettings(), answered: Answered? = nil,
    interleaving: SessionStore.Interleaving = SessionStore.Interleaving()
  ) throws {
    let coordinator = scene.coordinator
    let queue = coordinator.queue
    let log = log
    let logger = Logger(label: "test") { _ in log }
    let key = scene.fleet.key(SessionScene.coordinatorID)
    store = SessionStore(
      settings: settings, clock: scene.fleet.clock, signingClock: scene.fleet.clock,
      roster: { queue.heldRoster }, replayStore: queue.replayStore, metrics: queue.metrics,
      alerts: alertSink(logger, metrics: queue.metrics), logger: logger,
      frameFreshness: JobObjects.heartbeatFreshness, interleaving: interleaving)
    handlers = RecordedHandlers()
    sessions = SessionService(
      store: store,
      responder: ResponderIdentity(
        queue: queue, loadKey: { _ in key }, clock: scene.fleet.clock, logger: logger,
        failureLogWindow: settings.refusalAlertWindowSeconds),
      handlers: handlers, logger: logger)
    router = Router()
    if let answered { router.add(middleware: CountingMiddleware(answered: answered)) }
    router.add(middleware: DirectListenerMiddleware())
    router.add(middleware: FrameConnectionMiddleware(path: "/sessions/frames"))
    try CoordinatorAPI(
      queue: queue, clock: testClock(coordinator.clockGuard), sessions: sessions,
      limits: coordinator.limits(), logger: logger
    ).registerHandlers(
      on: RecordingTransport(transport: router, recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  }
}

/// A submit in a session whose connection closes while the submit runs is applied whole, and answered: only a claim
/// watches its connection, so the session goes on. The coordinator's frames are served as the application serves them,
/// its handlers recorded, with the submit's held until the connection has closed.
@Test(.timeLimit(.minutes(1))) func aSubmitInASessionWhoseConnectionClosesIsAppliedWhole() async throws {
  let scene = try await ServedScene()
  let queue = scene.coordinator.queue
  let answered = Answered()
  let served = try SessionsServed(scene, answered: answered)
  let (store, handlers, router, log) = (served.store, served.handlers, served.router, served.log)
  let submit = try #require(handlers.match(.post, "/jobs")).handler
  let reached = Mutex(false)
  let closed = Mutex(false)
  try handlers.record(
    { request, body, metadata in
      reached.withLock { $0 = true }
      try await eventually { closed.withLock { $0 } }
      return try await submit(request, body, metadata)
    }, for: RecordedHandlers.Route(method: .post, path: "/jobs"))

  try await Application(router: router).test(.live) { client in
    let session = try await client.openSession(try scene.initiator())
    let frame = try session.seal(signed("POST", "/jobs", try scene.fleet.jobSpec()))
    let submitter = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    submitter.connect()
    let answer = Task {
      try await submitter.post(
        "/sessions/frames", headers: [.contentType: sessionFrameMediaType], body: ByteBuffer(bytes: frame))
    }
    try await eventually { reached.withLock { $0 } }
    try await submitter.shutdown()
    answer.cancel()
    closed.withLock { $0 = true }
    // The handshake's finish, then the submit's.
    try await eventually { answered.value == 2 }
  }
  let jobs = try await queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 10, cursor: nil).jobs
  #expect(jobs.map(\.state) == [.queued])
  #expect(store.activeCount == 1)
  #expect(log.closeReasons.isEmpty)
}

/// Where a handler holds its request: `reached` once one is held, until ``open()``.
private final class Gate: Sendable {
  private let state = Mutex((reached: false, open: false))

  var reached: Bool { state.withLock { $0.reached } }

  func open() { state.withLock { $0.open = true } }

  func pass() async throws {
    state.withLock { $0.reached = true }
    try await eventually { state.withLock { $0.open } }
  }
}

/// One session per identity is refused as the application is made, with its range: a worker may hold a session for
/// its claim beside one for its other requests.
@Test(.timeLimit(.minutes(1))) func oneSessionPerIdentityIsRefusedAtStart() throws {
  var settings = SessionSettings()
  settings.perIdentity = 1
  #expect {
    _ = try Coordinator().application(sessionSettings: settings)
  } throws: { error in
    (error as? SessionSettings.OutOfRange).map(String.init(describing:))
      == "sessions_per_identity is 1; it must be from 2 to 16"
  }
  settings.perIdentity = 2
  _ = try Coordinator().application(sessionSettings: settings)
}

/// How a session ends while a claim in it waits.
enum ClaimSessionEnd: String, CaseIterable, Sendable {
  case maximumAge = "max_age"
  case evicted
  case peerClosed = "peer_closed"
  case clockReset = "clock_reset"
}

/// A session that ends while a claim in it waits withdraws the claim, whatever ends it, so a job submitted after is
/// never offered to it: it stays queued. The claim's frame is answered `session_unknown`. The sleeper never moves, so
/// only the session's end can end the wait. A hello ends the claim's session only when every other session of the
/// identity has a request in flight too, here a read held until the hello is taken.
@Test(.timeLimit(.minutes(1)), arguments: ClaimSessionEnd.allCases)
func aSessionEndedWhileItsClaimWaitsWithdrawsTheClaim(end: ClaimSessionEnd) async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  var settings = SessionSettings()
  settings.maximumAgeSeconds = 300
  settings.perIdentity = 2
  let served = try SessionsServed(scene, settings: settings)
  let (store, log) = (served.store, served.log)
  let read = Gate()
  let listJobs = try #require(served.handlers.match(.get, "/jobs")).handler
  try served.handlers.record(
    { request, body, metadata in
      try await read.pass()
      return try await listJobs(request, body, metadata)
    }, for: RecordedHandlers.Route(method: .get, path: "/jobs"))
  try await Application(router: served.router).test(.router) { client in
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let frame = try session.seal(signed("POST", "/attempts/claim", try fleet.claim(waitSeconds: 20)))
    let claimed = Task { try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType) }
    try await eventually { await queue.waitingClaims == 1 }

    switch end {
    case .maximumAge:
      fleet.clock.advance(by: 301)
      store.sweep()
    case .evicted:
      fleet.clock.advance(by: 1)
      let other = try await client.openSession(try scene.initiator(as: Fleet.mac))
      let reading = Task { try await client.read("/jobs", in: other) }
      try await eventually { read.reached }
      _ = try await client.openSession(try scene.initiator(as: Fleet.mac))
      read.open()
      #expect(try await value(of: reading) != nil)
    case .peerClosed:
      let close = try await client.post(
        "/sessions/frames", try #require(session.close()), mediaType: sessionFrameMediaType)
      #expect(close.status == .noContent)
    case .clockReset:
      store.closeAll(.clockReset)
    }
    try await eventually { await queue.waitingClaims == 0 }
    let answer = try await value(of: claimed)
    #expect(answer.status == .unauthorized)
    #expect(answer.problem?.reason == "session_unknown")
    #expect(log.closeReasons == [end.rawValue])

    guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .queued)
  }
}

/// A session whose claim waits is not idle, however long the claim waits: the sweep leaves it open, and the job
/// submitted meanwhile is offered to the claim in the session.
@Test(.timeLimit(.minutes(1))) func aSessionIsNotIdleWhileItsClaimWaits() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  var settings = SessionSettings()
  settings.idleSeconds = 60
  let served = try SessionsServed(scene, settings: settings)
  let (store, log) = (served.store, served.log)
  try await Application(router: served.router).test(.router) { client in
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let claim = try fleet.claim(waitSeconds: 20)
    let claimed = Task { try await client.send(signed("POST", "/attempts/claim", claim), in: session) }
    try await eventually { await queue.waitingClaims == 1 }

    fleet.clock.advance(by: 61)
    store.sweep()
    #expect(store.activeCount == 1)
    _ = try await queue.heartbeat(try fleet.heartbeat())
    guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    let response = try #require(try await value(of: claimed))
    #expect(response.status == 200)
    #expect(try JSONDecoder().decode(AssignmentBody.self, from: response.body).job_id == job.jobID)
  }
  #expect(log.closeReasons.isEmpty)
}

/// A worker that reopens its control session at its identity's least limit, the coordinator still holding the old one,
/// ends that stale control session, not its claim session, though the claim's frame is the older: the claim waiting
/// there is not withdrawn, and the job submitted after is offered to it in its session. The sleeper never moves, so
/// only the job can end the wait.
@Test(.timeLimit(.minutes(1))) func aReopenAtTheLimitEndsTheStaleControlSessionNotTheWaitingClaim()
  async throws
{
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  var settings = SessionSettings()
  settings.perIdentity = 2
  let served = try SessionsServed(scene, settings: settings)
  let log = served.log
  try await Application(router: served.router).test(.router) { client in
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let claimSession = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let claim = try fleet.claim(waitSeconds: 20)
    let claimed = Task { try await client.send(signed("POST", "/attempts/claim", claim), in: claimSession) }
    try await eventually { await queue.waitingClaims == 1 }
    fleet.clock.advance(by: 1)
    let control = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(
      try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: control)?.status
        == 200)
    fleet.clock.advance(by: 1)

    _ = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(log.closeReasons == ["evicted"])
    #expect(log.lines("session_closed").first?["session_id"]?.description == control.sessionID.description)
    #expect(await queue.waitingClaims == 1)
    let stale = try await client.post(
      "/sessions/frames", try #require(control.close()), mediaType: sessionFrameMediaType)
    #expect(stale.problem?.reason == "session_unknown")

    guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    let response = try #require(try await value(of: claimed))
    #expect(response.status == 200)
    #expect(try JSONDecoder().decode(AssignmentBody.self, from: response.body).job_id == job.jobID)
  }
  #expect(log.closeReasons == ["evicted"])
}

/// Which of a worker's two sessions it opens again.
enum ReopenedSession: String, CaseIterable, Sendable {
  case control
  case claim
}

/// A worker that says hello again while the coordinator still holds its earlier hello pending, as after an accept it
/// refused for a roster newer than its own, ends that pending session at its identity's least limit, not its other
/// session: a claim waiting in the claim session goes on waiting while the control session reopens, and the control
/// session goes on, though its last frame is older than the pending hello, while the claim session reopens. The sleeper
/// never moves, so only the job can end the claim's wait.
@Test(.timeLimit(.minutes(1)), arguments: ReopenedSession.allCases)
func aHelloAgainAtTheLimitEndsTheWorkersPendingSessionNotItsOther(reopened: ReopenedSession) async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  var settings = SessionSettings()
  settings.perIdentity = 2
  let served = try SessionsServed(scene, settings: settings)
  let log = served.log
  try await Application(router: served.router).test(.router) { client in
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let kept = try await client.openSession(try scene.initiator(as: Fleet.mac))
    var claimed: Task<SessionResponse?, any Error>?
    switch reopened {
    case .control:
      let claim = try fleet.claim(waitSeconds: 20)
      claimed = Task { try await client.send(signed("POST", "/attempts/claim", claim), in: kept) }
      try await eventually { await queue.waitingClaims == 1 }
    case .claim:
      #expect(
        try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: kept)?.status
          == 200)
    }
    fleet.clock.advance(by: 1)
    let given = try scene.initiator(as: Fleet.mac)
    #expect(try await client.post("/sessions", given.hello).status == .ok)
    fleet.clock.advance(by: 1)

    let reopenedSession = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(log.closeReasons == ["evicted"])
    #expect(log.lines("session_closed").first?["session_id"]?.description == given.sessionID.description)
    #expect(try await client.read("/jobs", in: reopenedSession) != nil)
    if let claimed {
      #expect(await queue.waitingClaims == 1)
      guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
        throw CoordinatorTestError.notCreated
      }
      let response = try #require(try await value(of: claimed))
      #expect(response.status == 200)
      #expect(try JSONDecoder().decode(AssignmentBody.self, from: response.body).job_id == job.jobID)
    } else {
      #expect(try await client.read("/jobs", in: kept) != nil)
    }
  }
  #expect(log.closeReasons == ["evicted"])
}

/// A claim answered once its wait runs out no longer holds its session: the next hello at the limit ends it as the
/// longest-idle session.
@Test(.timeLimit(.minutes(1))) func aClaimWhoseWaitRanOutLeavesItsSessionEvictable() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  var settings = SessionSettings()
  settings.perIdentity = 2
  let served = try SessionsServed(scene, settings: settings)
  let log = served.log
  try await Application(router: served.router).test(.router) { client in
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let claimSession = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(
      try await client.send(
        signed("POST", "/attempts/claim", try fleet.claim(waitSeconds: 0)), in: claimSession)?
        .status == 204)
    fleet.clock.advance(by: 1)
    let control = try await client.openSession(try scene.initiator(as: Fleet.mac))
    fleet.clock.advance(by: 1)

    _ = try await client.openSession(try scene.initiator(as: Fleet.mac))
    #expect(log.closeReasons == ["evicted"])
    #expect(
      log.lines("session_closed").first?["session_id"]?.description == claimSession.sessionID.description)
    #expect(try await client.read("/jobs", in: control) != nil)
  }
}

/// A session that ends after a claim's frame opened but before the store holds the claim as in flight leaves no
/// session to withdraw the claim later: it is withdrawn at once, never waits, and its frame is answered
/// `session_unknown`. The sleeper never moves, so a claim not withdrawn would wait for its whole bound.
@Test(.timeLimit(.minutes(1))) func aSessionEndedAsItsClaimIsTakenWithdrawsTheClaimAtOnce() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  let ending = Mutex<SessionStore?>(nil)
  var interleaving = SessionStore.Interleaving()
  interleaving.beforeRequestHeld = {
    ending.withLock { store in
      store?.closeAll(.clockReset)
      store = nil
    }
  }
  let served = try SessionsServed(scene, interleaving: interleaving)
  let (store, log) = (served.store, served.log)
  try await Application(router: served.router).test(.router) { client in
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let frame = try session.seal(signed("POST", "/attempts/claim", try fleet.claim(waitSeconds: 20)))
    ending.withLock { $0 = store }
    let claimed = Task { try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType) }
    let answer = try await value(of: claimed)
    #expect(answer.status == .unauthorized)
    #expect(answer.problem?.reason == "session_unknown")
    #expect(await queue.waitingClaims == 0)
    #expect(log.closeReasons == ["clock_reset"])

    guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .queued)
  }
}
