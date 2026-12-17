import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// Staleness is watched on its own timer: a worker whose heartbeats go unanswered still raises it, and raises
/// the outage itself.
@Test(.timeLimit(.minutes(1))) func aWorkerCutOffRaisesStalenessAndTheOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let running = Task { try? await engine.run() }
  // The heartbeat and the claim wait on a coordinator that never answers; only the watch sleeps.
  let heartbeat = try await setup.transport.nextHeartbeat()
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.fleet.clock.advance(by: 86_401)
  setup.clock.advance(by: .seconds(WorkerEngine.watchInterval))
  try await eventually { setup.alerts.all.count == 3 }
  #expect(
    setup.alerts.all == [
      .rosterStale(ageSeconds: 86_401, boundSeconds: 900),
      .rosterStale(ageSeconds: 86_401, boundSeconds: 86_400),
      .coordinatorUnreachable(unansweredSeconds: 86_401),
    ])
  running.cancel()
  heartbeat.answer(.unreachable)
  try await value(of: Task { await running.value })
}

/// `coordinator_unreachable` is raised once per outage, once no heartbeat has been answered for longer than the
/// coordinator's suspect threshold; the outage's end is logged.
@Test(.timeLimit(.minutes(1))) func anOutageIsRaisedOnceAndItsEndLogged() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let threshold = WorkerEngine.coordinatorUnreachableAfter
  setup.fleet.clock.advance(by: TimeInterval(threshold))
  await engine.watch()
  #expect(setup.alerts.all.isEmpty)
  setup.fleet.clock.advance(by: 1)
  await engine.watch()
  await engine.watch()
  #expect(setup.alerts.all == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])
  // A 5xx is the coordinator failing, not answering.
  let unavailable = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(
    .refused(CoordinatorProblem(status: 503, reason: "store_unavailable")))
  try await setup.advanceSleeper(by: .seconds(1))
  #expect(setup.log.entries("coordinator_reachable").isEmpty)
  setup.fleet.clock.advance(by: 9)
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply()))
  try await value(of: unavailable)
  #expect(
    setup.log.entries("coordinator_reachable").map { $0.metadata["unanswered_seconds"] }
      == ["\(threshold + 10)"])
  setup.fleet.clock.advance(by: TimeInterval(threshold + 1))
  await engine.watch()
  #expect(setup.alerts.all.count == 2)
}

/// Fencing now and then is the coordinator doing its job; three fenced attempts within an hour on one node is
/// raised, once per hour.
@Test(.timeLimit(.minutes(1))) func repeatedFencingIsRaisedOncePerWindow() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  for _ in 1...(WorkerEngine.fencedAttemptsAlertCount + 1) {
    try await setup.fence(try await setup.running(on: engine), on: engine)
    setup.fleet.clock.advance(by: 10)
  }
  #expect(
    setup.alerts.all == [
      .attemptsFencedRepeatedly(
        count: WorkerEngine.fencedAttemptsAlertCount, windowSeconds: WorkerEngine.fencedAttemptsWindow)
    ])
}

/// Fenced attempts further apart than the window are not raised.
@Test(.timeLimit(.minutes(1))) func fencingSpreadBeyondTheWindowIsNotRaised() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  for _ in 1...WorkerEngine.fencedAttemptsAlertCount {
    try await setup.fence(try await setup.running(on: engine), on: engine)
    setup.fleet.clock.advance(by: TimeInterval(WorkerEngine.fencedAttemptsWindow / 2 + 1))
    try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  }
  #expect(setup.alerts.all.isEmpty)
}

extension EngineSetup {
  func fence(_ offer: Offer, on engine: WorkerEngine) async throws {
    try await heartbeatRound(
      engine,
      reply: try reply(attempts: [
        AttemptAnswer(reference: offer.reference, status: .stop(.superseded, cancel: nil))
      ]))
    try await eventually { try attempt(offer.reference)?.phase == .fenced }
  }
}
