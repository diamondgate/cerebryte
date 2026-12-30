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
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// A heartbeat refused for its time, which a recent frame of its signer's own session carried, counts toward the
// signer's liveness and toward nothing else, and is answered as ever (docs/spec/job-queue.md, "Node liveness";
// docs/spec/session.md, "Liveness").

/// What a refused heartbeat's problem body carries.
private struct Refused: Decodable, Equatable {
  let reason: String
  let rosters: [String]?
  let clock: [String: Int64]?
  let clock_reset: String?
}

/// The queue's notices, kept.
private final class Notices: Sendable {
  private let given = Mutex<[QueueNotice]>([])
  var all: [QueueNotice] { given.withLock { $0 } }
  @Sendable func record(_ notice: QueueNotice) { given.withLock { $0.append(notice) } }
}

/// The Mac's heartbeat now, signed by a clock 600 s behind, valid 120 s: refused `expired`.
private func setBack(_ fleet: Fleet) throws -> Data {
  let issuedAt = fleet.clock.unixSeconds - 600
  return try fleet.heartbeat(
    issuedAt: issuedAt, clock: fleet.heartbeatClock(.behind, highWater: Fleet.start, at: issuedAt))
}

private func credits(_ queue: JobQueue) -> Double? {
  queue.metrics.value(MetricCatalog.nodeHeartbeatsCreditedTotal, ["node": Fleet.mac, "basis": "session"])
}

/// When the coordinator last heard from the Mac, and its liveness.
private func heard(_ coordinator: Coordinator) throws -> String? {
  try coordinator.database.withConnection { connection in
    try connection.row(
      "SELECT last_heartbeat_received_at || ' ' || liveness FROM nodes WHERE node_id = ?1", [.text(Fleet.mac)]
    ) { try $0.text(0) }
  }
}

/// `base`'s responder with none of its services. Its sweep waits by the real clock, so in a test that moves the fleet's
/// clock past the lost window a late one would mark the node lost; only the test sweeps here. `base` is held whole, as
/// its services are what hold the sessions.
private struct WithoutServices<Base: ApplicationProtocol>: ApplicationProtocol {
  let base: Base
  var responder: Base.Responder { get async throws { try await base.responder } }
  var logger: Logger { base.logger }
}

/// Set back 600 s, past the lost window, the Mac's heartbeats in its own session are each answered `expired`, with
/// nothing more, as ever, and each counts toward its liveness: it stays alive. A frame that comes more than 240 s
/// after its session's last counts for nothing, and the next one counts again; a copy of a frame is refused by the
/// session and counts for nothing.
@Test(.timeLimit(.minutes(1))) func aSetBackHeartbeatInItsOwnSessionIsAnsweredAsEverAndKeepsItsNodeAlive()
  async throws
{
  let notices = Notices()
  let scene = try await ServedScene(notices: notices.record)
  let fleet = scene.fleet
  let coordinator = scene.coordinator
  let queue = coordinator.queue
  try await WithoutServices(base: scene.application()).test(.router) { client in
    let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
    let taken = try #require(
      try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: session))
    #expect(taken.status == 200)
    var credited = 0
    var answer: SessionResponse?
    while fleet.clock.unixSeconds - Fleet.start <= QueuePolicy().nodeLostAfter + JobObjects.heartbeatInterval
    {
      fleet.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
      try await queue.sweep()
      answer = try await client.send(signed("POST", "/nodes/heartbeat", try setBack(fleet)), in: session)
      credited += 1
      try await queue.sweep()
      #expect(try heard(coordinator) == "\(fleet.clock.unixSeconds) alive")
    }
    let credit = try #require(answer)
    #expect(credit.status == 400)
    #expect(
      try JSONDecoder().decode(Refused.self, from: credit.body)
        == Refused(reason: "expired", rosters: nil, clock: nil, clock_reset: nil))
    #expect(credits(queue) == Double(credited))
    #expect(
      notices.all.last
        == .heartbeatCreditedInSession(
          node: Fleet.mac, issuedAt: fleet.clock.unixSeconds - 600, reason: "expired"))

    // A copy of a frame is refused by the session, before any request it carries is read.
    let frame = try session.seal(signed("POST", "/nodes/heartbeat", try setBack(fleet)))
    let first = try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType)
    #expect(first.status == .ok)
    _ = try session.open(Data(buffer: first.body))
    let copy = try await client.post("/sessions/frames", frame, mediaType: sessionFrameMediaType)
    #expect(copy.status != .ok)
    #expect(credits(queue) == Double(credited + 1))

    // More than 240 s after the session's last frame, a frame is no evidence; the one after it is.
    let lastHeard = try heard(coordinator)
    fleet.clock.advance(by: 241)
    let late = try #require(
      try await client.send(signed("POST", "/nodes/heartbeat", try setBack(fleet)), in: session))
    #expect(credits(queue) == Double(credited + 1))
    #expect(try heard(coordinator) == lastHeard)
    let next = try #require(
      try await client.send(signed("POST", "/nodes/heartbeat", try setBack(fleet)), in: session))
    #expect(credits(queue) == Double(credited + 2))
    #expect(try heard(coordinator) == "\(fleet.clock.unixSeconds) alive")
    // Credited or not, the answer is the same.
    #expect(late == next)
    #expect(next.status == credit.status)
    #expect(next.body == credit.body)
  }
}

/// A heartbeat a session's frame did not carry is no evidence of its signer, even with a peer named for its request,
/// as for one no session the coordinator answers carried: it counts for nothing.
@Test(.timeLimit(.minutes(1))) func aSetBackHeartbeatNoFrameCarriedCountsForNothing() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().testInSession(of: Fleet.mac) { client in
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    fleet.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    let answer = try await client.post("/nodes/heartbeat", try setBack(fleet))
    #expect(answer.status == .badRequest)
    #expect(answer.problem?.reason == "expired")
  }
  #expect(credits(coordinator.queue) == nil)
  #expect(try heard(coordinator) == "\(Fleet.start) alive")
}

/// A set-back heartbeat in a recent frame counts toward its node's liveness only in a session the direct listener took.
/// Through a relay it counts for nothing: no credit, no notice, and when the coordinator last heard from the node is
/// unchanged. A node can carry no `client` mark, so its hello through a relay is refused `relay_not_allowed`, and no
/// relayed session of its own carries its heartbeat; the gate on a relayed session's frames is
/// `onlyARecentFrameOfADirectSessionIsLivenessEvidence`'s in the store, and
/// `onlyARecentFrameOfADirectSessionReachesAHandlerAsEvidence`'s in the dispatcher.
@Test(.timeLimit(.minutes(1)), arguments: [RequestOrigin.direct, .relay])
func aSetBackHeartbeatCountsOnlyInADirectSession(from origin: RequestOrigin) async throws {
  let notices = Notices()
  let scene = try await ServedScene(notices: notices.record)
  let fleet = scene.fleet
  let coordinator = scene.coordinator
  let queue = coordinator.queue
  let served = try ServedFromBothOrigins(scene)
  let heardBefore = try heard(coordinator)
  try await served.test { client in
    try await arriving(on: origin) {
      guard origin == .direct else {
        let refused = try await client.post("/sessions", try scene.initiator(as: Fleet.mac).hello)
        #expect(refused.status == .forbidden)
        #expect(refused.problem?.reason == "relay_not_allowed")
        return
      }
      let session = try await client.openSession(try scene.initiator(as: Fleet.mac))
      let taken = try #require(
        try await client.send(signed("POST", "/nodes/heartbeat", try fleet.heartbeat()), in: session))
      #expect(taken.status == 200)
      fleet.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
      let answer = try #require(
        try await client.send(signed("POST", "/nodes/heartbeat", try setBack(fleet)), in: session))
      #expect(answer.status == 400)
      #expect(
        try JSONDecoder().decode(Refused.self, from: answer.body)
          == Refused(reason: "expired", rosters: nil, clock: nil, clock_reset: nil))
    }
  }
  try await queue.sweep()
  if origin == .direct {
    #expect(credits(queue) == 1)
    #expect(try heard(coordinator) == "\(fleet.clock.unixSeconds) alive")
    #expect(
      notices.all.last
        == .heartbeatCreditedInSession(
          node: Fleet.mac, issuedAt: fleet.clock.unixSeconds - 600, reason: "expired"))
  } else {
    #expect(credits(queue) == nil)
    #expect(try heard(coordinator) == heardBefore)
    #expect(!notices.all.contains { if case .heartbeatCreditedInSession = $0 { true } else { false } })
  }
}

/// Each session credit is logged at info with the node, its basis, when the heartbeat was signed and why it was
/// refused; the alert says which node, for how long it has been silent and what to do; its clearing says why.
@Test(.timeLimit(.minutes(1))) func aSessionCreditAndItsAlertAreLogged() {
  let log = CapturedLog()
  let notices = CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })
  notices(.heartbeatCreditedInSession(node: Fleet.mac, issuedAt: 1_799_999_400, reason: "expired"))
  notices(.nodeLivenessCreditedCleared(node: Fleet.mac, reason: .heartbeatTaken))
  alertSink(Logger(label: "test") { _ in log }).queueAlerts(
    .nodeLivenessCredited(node: Fleet.mac, silentSeconds: 195, lostAfterSeconds: 180))
  #expect(
    log.all.map(\.1) == [
      "node_heartbeat_credited", "node_liveness_credited_cleared", "node_liveness_credited",
    ])
  #expect(log.all.map(\.0) == [.info, .info, .warning])
  #expect(
    log.all.map { $0.2.mapValues { "\($0)" } } == [
      ["node_id": Fleet.mac, "basis": "session", "issued_at": "1799999400", "reason": "expired"],
      ["node_id": Fleet.mac, "reason": "heartbeat_taken"],
      [
        "alert": "true", "node_id": Fleet.mac, "silent_seconds": "195", "lost_after_seconds": "180",
        "fix":
          "the node's clock is likely set back or ahead, and it hears no stop or cancel meanwhile: check its clock "
          + "against a trusted time source; when several nodes raise this at once, check the coordinator's own "
          + "clock first, as a bad forward step of it (clock_stepped_forward) leaves every node alive on credits "
          + "(docs/operations.md, \"Nodes alive on credits\")",
      ],
    ])
}

// MARK: The frame's timing

/// The coordinator's monotonic clock, moved by hand apart from its wall clock.
private final class HandMonotonic: Sendable {
  private let elapsed = Mutex(Duration.zero)
  var now: Duration { elapsed.withLock { $0 } }
  func advance(by duration: Duration) { elapsed.withLock { $0 += duration } }
}

/// A store whose frames are timed by `monotonic`, its wall clock the scene's.
private func timedStore(_ scene: SessionScene, _ monotonic: HandMonotonic) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test")
  let instruments = sessionInstruments(logger)
  return SessionStore(
    settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: logger, frameFreshness: JobObjects.heartbeatFreshness,
    elapsed: { monotonic.now })
}

/// Whether the store takes one request of `session` as recent, answering it.
private func recent(_ store: SessionStore, _ session: InitiatorSession) throws -> Bool {
  guard
    case .request(_, let exchange) = try store.receive(
      try session.seal(SessionRequest(method: "GET", path: "/jobs")), from: .direct)
  else { throw SessionSceneError.unexpected("no request") }
  _ = try session.open(
    try store.respond(SessionResponse(status: 200), to: exchange, fallback: SessionResponse(status: 500)))
  return exchange.recent
}

/// A frame is recent when it opens no later than 240 s after its session's last frame either way, by the monotonic
/// clock alone, whatever the wall clock does meanwhile.
@Test(.timeLimit(.minutes(1))) func aFrameIsRecentByTheMonotonicClockAlone() throws {
  let scene = try SessionScene()
  let monotonic = HandMonotonic()
  let store = timedStore(scene, monotonic)
  let handshake = try scene.initiator(as: Fleet.mac)
  let (session, finish) = try handshake.accept(
    try store.open(handshake.hello, as: scene.identity, from: .direct))
  guard case .opened = try store.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  var seen: [Bool] = []
  for (wall, elapsed) in [(0, 240), (0, 241), (0, 0), (1_000, 10), (10, 300), (0, 1)]
    as [(TimeInterval, Int64)]
  {
    scene.clock.advance(by: wall)
    monotonic.advance(by: .seconds(elapsed))
    seen.append(try recent(store, session))
  }
  #expect(seen == [true, false, true, true, false, true])
}

/// A frame that does not open moves nothing: neither a copy of the last request nor one whose counter is not the next
/// one makes the session's next request any more recent.
@Test(.timeLimit(.minutes(1))) func aFrameThatDoesNotOpenIsNoEvidence() throws {
  let scene = try SessionScene()
  let monotonic = HandMonotonic()
  let store = timedStore(scene, monotonic)
  let handshake = try scene.initiator(as: Fleet.mac)
  let (session, finish) = try handshake.accept(
    try store.open(handshake.hello, as: scene.identity, from: .direct))
  guard case .opened = try store.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  let request = SessionRequest(method: "GET", path: "/jobs")
  let answered = try session.seal(request)
  guard case .request(_, let exchange) = try store.receive(answered, from: .direct) else {
    throw SessionSceneError.unexpected("no request")
  }
  _ = try session.open(
    try store.respond(SessionResponse(status: 200), to: exchange, fallback: SessionResponse(status: 500)))
  monotonic.advance(by: .seconds(200))
  let next = try session.seal(request)
  var wrongCounter = next
  wrongCounter[Frame.headerCount - 1] ^= 0x7f
  for refused in [answered, wrongCounter] {
    #expect(throws: SessionRefusal.self) { try store.receive(refused, from: .direct) }
  }
  monotonic.advance(by: .seconds(100))
  guard case .request(_, let late) = try store.receive(next, from: .direct) else {
    throw SessionSceneError.unexpected("no request")
  }
  #expect(late.recent == false)
}

/// A frame opened before its session's previous frame time was recorded, as a request whose close opened after it
/// on another connection but took the lock first, is not recent, and leaves that time as it was.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (700, false, 1_000), (999, false, 1_000), (1_000, true, 1_000), (1_240, true, 1_240),
    (1_241, false, 1_241),
  ] as [(Int64, Bool, Int64)])
func aFrameIsTimedOnlyForwardFromItsSessionsLast(opened: Int64, recent: Bool, last: Int64) {
  let timing = SessionStore.frameTiming(
    openedAt: .seconds(opened), after: .seconds(1_000), within: JobObjects.heartbeatFreshness)
  #expect(timing.recent == recent)
  #expect(timing.last == .seconds(last))
}

/// The store takes a request that opened before the time it recorded for its session's last frame as not recent.
@Test(.timeLimit(.minutes(1))) func aRequestOpenedBeforeTheLastFrameTimeIsNotRecent() throws {
  let scene = try SessionScene()
  let monotonic = HandMonotonic()
  let store = timedStore(scene, monotonic)
  let handshake = try scene.initiator(as: Fleet.mac)
  let (session, finish) = try handshake.accept(
    try store.open(handshake.hello, as: scene.identity, from: .direct))
  guard case .opened = try store.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  monotonic.advance(by: .seconds(100))
  #expect(try recent(store, session))
  // Back past the time its response was sealed at, as no monotonic clock goes, to open the next request before it.
  monotonic.advance(by: .seconds(-50))
  #expect(try recent(store, session) == false)
}

/// A session's first request is timed from before its accept was made, which its peer opened before it sealed the
/// finish and the request: a finish that came late moves it no later.
@Test(.timeLimit(.minutes(1))) func aSessionsFirstRequestIsTimedFromItsAccept() throws {
  let scene = try SessionScene()
  let monotonic = HandMonotonic()
  let store = timedStore(scene, monotonic)
  let handshake = try scene.initiator(as: Fleet.mac)
  let (session, finish) = try handshake.accept(
    try store.open(handshake.hello, as: scene.identity, from: .direct))
  monotonic.advance(by: .seconds(20))
  guard case .opened = try store.receive(finish, from: .direct) else {
    throw SessionSceneError.unexpected("not opened")
  }
  monotonic.advance(by: .seconds(221))
  #expect(try recent(store, session) == false)
}
