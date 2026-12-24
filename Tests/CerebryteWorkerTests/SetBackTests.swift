import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue
@_spi(Testing) @testable import CerebryteStorage
@testable import CerebryteWorker

// A worker whose clock is set back, `holding` or `behind` its mark, has its heartbeats refused `stale_heartbeat`
// until its clock passes the last one taken, and the coordinator counts each toward the node's liveness
// (docs/spec/job-queue.md, "Node liveness"). So the worker counts that refusal as an answer, and raises no outage.

/// Moves the worker's system clock `seconds` ahead and, once its guard has read it, back again: the worker is then
/// that far behind its mark.
private func turnBack(_ setup: EngineSetup, _ engine: WorkerEngine, by seconds: TimeInterval) async {
  setup.fleet.clock.advance(by: seconds)
  _ = await engine.environment.clockGuard.status
  setup.fleet.clock.advance(by: -seconds)
}

/// One heartbeat round, refused with `status` and `reason`.
private func refusedHeartbeat(
  _ engine: WorkerEngine, in setup: EngineSetup, status: Int, reason: String
) async throws {
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(
    .refused(CoordinatorProblem(status: status, reason: reason)))
  try await value(of: round)
}

private func outages(_ setup: EngineSetup) -> Int {
  setup.alerts.all.filter { if case .coordinatorUnreachable = $0 { true } else { false } }.count
}

/// How far a worker is set back, and the state its guard is in for it.
enum SetBackStep: Int64, CaseIterable, CustomTestStringConvertible {
  /// Within the default backwards limit, 5 s.
  case holding = 3
  case behind = 600

  var testDescription: String { "\(self)" }

  var state: ClockState {
    switch self {
    case .holding: .holding
    case .behind: .behind
    }
  }
}

/// While the worker is set back, a heartbeat refused `stale_heartbeat` is an answer: the coordinator counts it
/// toward the node's liveness. No outage is raised while those refusals go on; once they stop, it is, as ever.
@Test(.timeLimit(.minutes(1)), arguments: SetBackStep.allCases)
func aWorkerSetBackRaisesNoOutageWhileItsHeartbeatsAreRefusedStale(_ step: SetBackStep) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  await turnBack(setup, engine, by: TimeInterval(step.rawValue))
  #expect(await engine.environment.clockGuard.status.state == step.state)
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  for _ in 0..<3 {
    setup.clock.advance(by: .seconds(threshold))
    try await refusedHeartbeat(engine, in: setup, status: 409, reason: "stale_heartbeat")
    await engine.watch()
  }
  #expect(outages(setup) == 0)
  setup.clock.advance(by: .seconds(threshold + 1))
  await engine.watch()
  #expect(outages(setup) == 1)
}

/// A refusal the coordinator counts toward nothing is no answer: `stale_heartbeat` to a worker whose clock is `ok`,
/// as when a heartbeat signed earlier arrives late, any other refusal to a worker set back, and a time's reason under
/// another status than the coordinator refuses for it with.
enum UncountedRefusal: String, CaseIterable, CustomTestStringConvertible {
  case staleWhileOk
  case replayedWhileBehind
  case signedBeforeResetWhileBehind
  case staleHeartbeatAsAnotherStatusWhileBehind
  case expiredAsAnotherStatusWhileBehind

  var testDescription: String { rawValue }

  var step: SetBackStep? {
    switch self {
    case .staleWhileOk: nil
    case .replayedWhileBehind, .signedBeforeResetWhileBehind, .staleHeartbeatAsAnotherStatusWhileBehind,
      .expiredAsAnotherStatusWhileBehind:
      .behind
    }
  }

  var problem: (status: Int, reason: String) {
    switch self {
    case .staleWhileOk: (409, "stale_heartbeat")
    case .replayedWhileBehind: (409, "replayed")
    case .signedBeforeResetWhileBehind: (409, "signed_before_reset")
    case .staleHeartbeatAsAnotherStatusWhileBehind: (400, "stale_heartbeat")
    case .expiredAsAnotherStatusWhileBehind: (409, "expired")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: UncountedRefusal.allCases)
func aRefusalTheCoordinatorCountsTowardNothingStillRaisesTheOutage(_ refusal: UncountedRefusal) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  if let step = refusal.step {
    await turnBack(setup, engine, by: TimeInterval(step.rawValue))
    #expect(await engine.environment.clockGuard.status.state == step.state)
  } else {
    #expect(await engine.environment.clockGuard.status.state == .ok)
  }
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  setup.clock.advance(by: .seconds(threshold))
  try await refusedHeartbeat(
    engine, in: setup, status: refusal.problem.status, reason: refusal.problem.reason)
  await engine.watch()
  #expect(outages(setup) == 0)
  setup.clock.advance(by: .seconds(1))
  try await refusedHeartbeat(
    engine, in: setup, status: refusal.problem.status, reason: refusal.problem.reason)
  await engine.watch()
  #expect(outages(setup) == 1)
}

/// A heartbeat refused for its time, `expired` or `not_yet_valid`, is an answer whatever the guard's state: only a
/// session carries a heartbeat, the coordinator judges no heartbeat's time outside one, and it may count the refusal
/// toward the node's liveness, as for a worker set back further than a heartbeat stays fresh, or ahead past the
/// tolerance. No outage is raised while those refusals go on; once they stop, it is, as ever. Each episode of them
/// still raises `clock_skew_suspected`, once.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(nil, "expired"), (.behind, "expired"), (nil, "not_yet_valid")] as [(SetBackStep?, String)])
func aHeartbeatRefusedForItsTimeIsAnAnswer(_ step: SetBackStep?, reason: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  if let step { await turnBack(setup, engine, by: TimeInterval(step.rawValue)) }
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  for _ in 0..<3 {
    setup.clock.advance(by: .seconds(threshold))
    try await refusedHeartbeat(engine, in: setup, status: 400, reason: reason)
    await engine.watch()
  }
  #expect(outages(setup) == 0)
  #expect(
    setup.alerts.all.filter { if case .clockSkewSuspected = $0 { true } else { false } }
      == [.clockSkewSuspected(reason: reason)])
  setup.clock.advance(by: .seconds(threshold + 1))
  await engine.watch()
  #expect(outages(setup) == 1)
}

/// The state a heartbeat was signed under decides whether its stale refusal is an answer, as it decides for the
/// coordinator whether to count it, whatever the guard says by the time the refusal arrives: one signed while
/// set back and refused after the clock came back is an answer, and one signed while `ok` and refused after the
/// clock went back is not.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func theStateAHeartbeatWasSignedUnderDecidesWhetherItsStaleRefusalIsAnAnswer(signedSetBack: Bool) async throws
{
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  if signedSetBack { await turnBack(setup, engine, by: TimeInterval(SetBackStep.behind.rawValue)) }
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  setup.clock.advance(by: .seconds(threshold))
  let round = Task { try await engine.heartbeat() }
  let sent = try await setup.transport.nextHeartbeat()
  let reported = try sent.body(HeartbeatBody.self).clock.state
  #expect(reported == (signedSetBack ? .behind : .ok))
  if signedSetBack {
    setup.fleet.clock.advance(by: TimeInterval(SetBackStep.behind.rawValue))
  } else {
    await turnBack(setup, engine, by: TimeInterval(SetBackStep.behind.rawValue))
  }
  #expect(await engine.environment.clockGuard.status.state == (signedSetBack ? .ok : .behind))
  sent.answer(.refused(CoordinatorProblem(status: 409, reason: "stale_heartbeat")))
  try await value(of: round)
  setup.clock.advance(by: .seconds(1))
  await engine.watch()
  #expect(outages(setup) == (signedSetBack ? 0 : 1))
}

/// A worker set back by the highest backwards limit, 60 s, is `holding`, and its heartbeats, their `clock` made as
/// the worker makes it from its guard, are stale until its clock passes the last one taken. With liveness at its
/// lowest, suspect after 30 s and lost after 60 s, the node is neither while it heartbeats, a heartbeat a second
/// late on the way included, and its attempt runs on; without the credit it would be suspect, then lost.
@Test(.timeLimit(.minutes(1))) func aWorkerHoldingAtTheHighestLimitStaysAliveAtTheLowestLiveness()
  async throws
{
  let fleet = try Fleet()
  let database = try inMemoryCoordinatorDatabase()
  var tuning = QueuePolicy.Tuning()
  tuning.nodeSuspectAfter = 30
  tuning.nodeLostAfter = 60
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests(), policy: try QueuePolicy(tuning))
  let system = ManualClock(fleet.clock.unixSeconds)
  var settings = ClockGuardSettings()
  settings.backwardsLimitSeconds = ClockGuardSettings.backwardsLimitRange.upperBound
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: try inMemoryWorkerDatabase()), followingSystem: system,
    settings: settings,
    markWriteInterval: ClockGuard.workerMarkWriteInterval)
  var running: [AttemptReference] = []
  /// The node's heartbeat signed now by its clock, its `clock` as the worker reports its guard.
  func heartbeat() throws -> Data {
    let issuedAt = system.unixSeconds
    let status = clockGuard.status
    return try fleet.sign(
      .heartbeat,
      body: try fleet.encode(
        HeartbeatBody(
          capacity: Fleet.defaultCapacity, running: running,
          clock: HeartbeatClock(status, appliedReset: nil, sentAt: issuedAt * 1_000, lastExchange: nil))),
      by: Fleet.mac, issuedAt: issuedAt, lifetime: 120)
  }
  func node() throws -> String? {
    try database.withConnection { connection in
      try connection.row(
        "SELECT last_heartbeat_issued_at || ' ' || liveness FROM nodes WHERE node_id = ?1", [.text(Fleet.mac)]
      ) { try $0.text(0) }
    }
  }
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    Issue.record("the job was not created")
    return
  }
  let taken = system.unixSeconds
  _ = try await queue.heartbeat(try heartbeat())
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  let claimed = try await queue.claim(try fleet.claim(by: Fleet.mac))
  guard case .offer(let offer) = claimed else {
    Issue.record("no offer: \(claimed)")
    return
  }
  _ = try await queue.start(
    try fleet.start(offer.jobID, attempt: offer.attempt, by: Fleet.mac), jobID: offer.jobID,
    attempt: offer.attempt)
  running = [AttemptReference(jobID: job.jobID, attempt: offer.attempt)]
  #expect(clockGuard.status == ClockStatus(state: .ok, highWater: taken, behindSeconds: 0))

  system.advance(by: -TimeInterval(settings.backwardsLimitSeconds))
  var credited = 0
  while system.unixSeconds + JobObjects.heartbeatInterval < taken {
    fleet.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    system.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    try await queue.sweep()
    #expect(clockGuard.status.state == .holding)
    let refused = try heartbeat()
    await expectRefused(.staleHeartbeat) { try await queue.heartbeat(refused) }
    credited += 1
    try await queue.sweep()
    #expect(try node() == "\(taken) alive")
  }
  #expect(credited == 3)
  fleet.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval + 1))
  system.advance(by: TimeInterval(JobObjects.heartbeatInterval + 1))
  try await queue.sweep()
  #expect(fleet.clock.unixSeconds - taken > tuning.nodeLostAfter)
  #expect(try node() == "\(taken) alive")
  #expect(
    queue.metrics.value(
      MetricCatalog.nodeHeartbeatsCreditedTotal, ["node": Fleet.mac, "basis": "mark"]) == Double(credited))
  #expect(clockGuard.status.state == .ok)
  let reply = try await queue.heartbeat(try heartbeat())
  #expect(reply.attempts.map(\.attempt) == [offer.attempt])
  #expect(try node() == "\(system.unixSeconds) alive")
  #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .running)
}

private func expectRefused<T>(
  _ expected: QueueRejection, sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> T
) async {
  do {
    _ = try await body()
    Issue.record("expected \(expected.reason), but it succeeded", sourceLocation: sourceLocation)
  } catch {
    #expect(error as? QueueRejection == expected, sourceLocation: sourceLocation)
  }
}
