import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator

// The coordinator judges time by its clock guard (docs/spec/time.md): what it verifies, signs and sweeps by never goes
// back, whatever its system clock does, and a restart keeps the mark.

/// A coordinator state directory holding the fleet's trust file and its genesis roster with a checkpoint.
private func coordinatorState(_ fleet: Fleet) throws -> TemporaryDirectory {
  let directory = try TemporaryDirectory()
  try fleet.writeTrustFile(in: directory.path)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
  let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  let held = try #require(store.adopt(fleet.roster.encoded, onto: nil).held)
  _ = try store.adoptCheckpoint(try fleet.checkpoint(of: fleet.roster), onto: held)
  return directory
}

/// Starts the coordinator on `directory`, its system clock the fleet's.
private func start(_ directory: TemporaryDirectory, _ fleet: Fleet) async throws -> OpenedQueue {
  try await CoordinatorServer.openQueue(
    stateDirectory: directory.path, clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(),
    alerts: { _ in }, metrics: .forTests())
}

private func application(_ opened: OpenedQueue, log: CapturedLog? = nil) throws -> some ApplicationProtocol {
  let logger = log.map { log in Logger(label: "test") { _ in log } } ?? Logger(label: "test")
  return try CoordinatorServer.makeApplication(
    queue: opened.queue, clockGuard: opened.clockGuard,
    alerts: alertSink(logger, metrics: opened.queue.metrics),
    configuration: .init(port: 0), logger: logger)
}

/// A heartbeat by `node` whose last fresh second is `seconds` before `time`.
private func heartbeat(by node: String, freshUntil seconds: Int64, before time: Int64, _ fleet: Fleet) throws
  -> Data
{
  try fleet.heartbeat(by: node, issuedAt: time - seconds - SignedObjectVerifier.clockTolerance - 60)
}

/// A system clock turned back less than the backwards limit leaves the coordinator holding at its mark: an object
/// fresh by the system clock but expired by the mark is refused, one fresh at the mark accepted.
@Test(.timeLimit(.minutes(1))) func aCoordinatorWhoseClockIsTurnedBackJudgesByItsMark() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let opened = try await start(directory, fleet)
  let marked = Fleet.start + 300
  try await application(opened).test(.router) { client in
    fleet.clock.advance(by: 300)
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    fleet.clock.advance(by: -4)
    let stale = try await client.post(
      "/nodes/heartbeat", try heartbeat(by: Fleet.otherMac, freshUntil: 2, before: marked, fleet))
    #expect(stale.status == .badRequest)
    #expect(stale.problem?.reason == "expired")
    let fresh = try heartbeat(by: Fleet.linux, freshUntil: 0, before: marked, fleet)
    #expect(try await client.post("/nodes/heartbeat", fresh).status == .ok)
  }
  #expect(opened.clockGuard.status == ClockStatus(state: .holding, highWater: marked, behindSeconds: 4))
}

/// A restart keeps the mark: the coordinator writes it as it runs and at shutdown, so one started again with its
/// clock turned back still judges by it.
@Test(.timeLimit(.minutes(1))) func aRestartedCoordinatorKeepsItsMark() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let marked = Fleet.start + 300
  do {
    let opened = try await start(directory, fleet)
    try await application(opened).test(.live) { client in
      fleet.clock.advance(by: 300)
      let heartbeat = try fleet.heartbeat()
      let answer = try await client.post("/nodes/heartbeat", heartbeat)
      #expect(answer.status == .ok)
    }
  }
  fleet.clock.advance(by: -4)
  let restarted = try await start(directory, fleet)
  #expect(restarted.clockGuard.status == ClockStatus(state: .holding, highWater: marked, behindSeconds: 4))
  try await application(restarted).test(.router) { client in
    let stale = try await client.post(
      "/nodes/heartbeat", try heartbeat(by: Fleet.otherMac, freshUntil: 2, before: marked, fleet))
    #expect(stale.problem?.reason == "expired")
  }
}

/// A clock stepped back past the limit never stops the coordinator: it starts behind, loads its roster and answers
/// its health check, and its time stays at the mark.
@Test(.timeLimit(.minutes(1))) func aCoordinatorWhoseClockWasSteppedBackStillStarts() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
    fleet.clock.advance(by: 600)
    try clockGuard.flush()
  }
  fleet.clock.advance(by: -600)
  let log = CapturedLog()
  let opened = try await start(directory, fleet)
  #expect(
    opened.clockGuard.status == ClockStatus(state: .behind, highWater: Fleet.start + 600, behindSeconds: 600))
  #expect(opened.queue.heldRoster?.roster.document.version == 1)
  #expect(Int64(opened.clockGuard.clock.now().timeIntervalSince1970) == Fleet.start + 600)
  try await application(opened, log: log).test(.router) { client in
    let health = try await client.execute(uri: "/health", method: .get)
    #expect(health.status == .ok)
  }
}

/// The coordinator signs its session accept by its mark, as everything it judges: the accept a clock turned back
/// within the limit answers with is issued at the mark, not at the system clock.
@Test(.timeLimit(.minutes(1))) func theCoordinatorSignsItsAcceptByItsMark() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  let routing = try SessionScene.routing(fleet)
  _ = try await coordinator.queue.publishRoster(routing.encoded)
  let pinning = try await coordinator.queue.pinCoordinatorIdentity(
    nodeID: SessionScene.coordinatorID, publicKey: fleet.key(SessionScene.coordinatorID).publicKey,
    requestID: UUID())
  guard case .pinned = pinning else { throw SessionSceneError.unexpected("not pinned") }
  let key = fleet.key(SessionScene.coordinatorID)
  try await coordinator.application(responderKey: { _ in key }).test(.router) { client in
    fleet.clock.advance(by: 300)
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    fleet.clock.advance(by: -4)
    let initiator = try SessionInitiator(
      identity: SessionIdentity(id: Fleet.laptop, key: fleet.key(Fleet.laptop)),
      responder: SessionScene.coordinatorID, roster: routing, highestEpochSeen: routing.document.epoch,
      clock: fleet.clock)
    let accepted = try await client.post("/sessions", initiator.hello)
    #expect(accepted.status == .ok)
    #expect(try SignedObject(parsing: Data(buffer: accepted.body)).header.issuedAt == Fleet.start + 300)
  }
}
