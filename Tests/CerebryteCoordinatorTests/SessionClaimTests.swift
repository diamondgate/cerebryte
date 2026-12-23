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

// A claim inside a session (docs/spec/session.md, "Use"): it waits for work as outside one, and a claim whose
// connection closes is withdrawn as outside one; its session, left with a request that has no response, ends. Every
// other request a frame carries runs to completion whether or not its connection stays open.

/// A signed object as a session's request carries it.
private func signed(_ method: String, _ path: String, _ object: Data) -> SessionRequest {
  SessionRequest(method: method, path: path, contentType: signedObjectMediaType, body: object)
}

/// A claim in a session waits for work, as outside one, and is answered in the session with its offer. The sleeper
/// never moves, so only the job submitted meanwhile ends the wait.
@Test(.timeLimit(.minutes(1))) func aClaimInASessionWaitsAndIsAnsweredWithAnOffer() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  try await scene.application().test(.router) { client in
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    await scene.coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let claim = try fleet.claim(waitSeconds: 20)
    let claimed = Task { try await client.send(signed("POST", "/attempts/claim", claim), in: session) }
    try await eventually { await scene.coordinator.queue.waitingClaims == 1 }
    let submitted = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self)
    let response = try #require(try await value(of: claimed))
    #expect(response.status == 200)
    #expect(try JSONDecoder().decode(AssignmentBody.self, from: response.body).job_id == submitted.job_id)
  }
}

/// A claim in a session whose connection closes is withdrawn at once and never offered a job, as outside a session.
/// The claim has no response, so its session ends, `exchange_abandoned`, and a frame naming it is refused: the peer
/// opens a new one. The sleeper never moves, so only the disconnect can end the wait.
@Test(.timeLimit(.minutes(1))) func closingTheConnectionWithdrawsAClaimInASessionAndEndsTheSession()
  async throws
{
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let queue = scene.coordinator.queue
  let log = CapturedLog()
  let key = fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(.init(port: 0), log: log, responderKey: { _ in key }).test(.live) {
    client in
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let frame = try session.seal(signed("POST", "/attempts/claim", try fleet.claim(waitSeconds: 20)))
    let claimant = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    claimant.connect()
    let answer = Task {
      try await claimant.post(
        "/sessions/frames", headers: [.contentType: sessionFrameMediaType], body: ByteBuffer(bytes: frame))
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

/// A submit in a session whose connection closes while the submit runs is applied whole, and answered: only a claim
/// watches its connection, so the session goes on. The coordinator's frames are served as the application serves them,
/// its handlers recorded, with the submit's held until the connection has closed.
@Test(.timeLimit(.minutes(1))) func aSubmitInASessionWhoseConnectionClosesIsAppliedWhole() async throws {
  let scene = try await ServedScene()
  let coordinator = scene.coordinator
  let queue = coordinator.queue
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let key = scene.fleet.key(SessionScene.coordinatorID)
  let store = SessionStore(
    settings: SessionSettings(), clock: scene.fleet.clock, signingClock: scene.fleet.clock,
    roster: { queue.heldRoster }, replayStore: queue.replayStore, metrics: queue.metrics,
    alerts: alertSink(logger, metrics: queue.metrics), logger: logger)
  let handlers = RecordedHandlers()
  let sessions = SessionService(
    store: store, responder: ResponderIdentity(queue: queue, loadKey: { _ in key }, clock: scene.fleet.clock),
    handlers: handlers, logger: logger)
  let answered = Answered()
  let router = Router()
  router.add(middleware: CountingMiddleware(answered: answered))
  router.add(middleware: FrameConnectionMiddleware(path: "/sessions/frames"))
  try CoordinatorAPI(
    queue: queue, clock: testClock(coordinator.clockGuard), sessions: sessions, limits: coordinator.limits(),
    logger: logger
  ).registerHandlers(
    on: RecordingTransport(transport: router, recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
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
