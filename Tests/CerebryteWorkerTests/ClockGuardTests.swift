import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@_spi(Testing) @testable import CerebryteStorage
@testable import CerebryteWorker

// The worker judges time by its clock guard and signs by its system clock (docs/spec/time.md): what it verifies
// never goes back, what it sends says what its clock reads, and a restart keeps the mark.

/// The genesis roster with a checkpoint whose last fresh second is `seconds` before `time`.
private func rosters(checkpointFreshUntil seconds: Int64, before time: Int64, _ fleet: Fleet) throws
  -> DeliveredRosters
{
  let lifetime: Int64 = 300
  return DeliveredRosters(
    rosters: [fleet.roster.encoded], rosterVersion: 1,
    checkpoint: try fleet.checkpoint(
      of: fleet.roster, issuedAt: time - seconds - SignedObjectVerifier.clockTolerance - lifetime,
      lifetime: lifetime))
}

/// One heartbeat round answered with `reply`; returns the time the heartbeat was signed at.
private func heartbeatSignedAt(_ setup: EngineSetup, _ engine: WorkerEngine, reply: HeartbeatReply)
  async throws -> Int64
{
  let round = Task { try await engine.heartbeat() }
  let request = try await setup.transport.nextHeartbeat()
  let issuedAt = try request.object.header.issuedAt
  request.answer(.heartbeat(reply))
  try await value(of: round)
  return issuedAt
}

/// A system clock turned back less than the backwards limit leaves the worker holding at its mark: a checkpoint
/// fresh by the system clock but expired by the mark is refused, while the heartbeat carrying it is signed at what
/// the system clock reads.
@Test(.timeLimit(.minutes(1))) func aWorkerWhoseClockIsTurnedBackJudgesByItsMarkAndSignsByItsClock()
  async throws
{
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let marked = Fleet.start + 300
  setup.fleet.clock.advance(by: 300)
  await engine.watch()
  setup.fleet.clock.advance(by: -4)
  let signedAt = try await heartbeatSignedAt(
    setup, engine,
    reply: try setup.reply(rosters: try rosters(checkpointFreshUntil: 2, before: marked, setup.fleet)))
  #expect(signedAt == marked - 4)
  #expect(
    setup.log.entries("roster_checkpoint_delivery_refused").map { $0.metadata["reason"] } == ["expired"])
  #expect(
    await engine.environment.clockGuard.status
      == ClockStatus(state: .holding, highWater: marked, behindSeconds: 4))
}

/// One fresh at the mark is taken: it is the mark, not a stopped clock, that judges.
@Test(.timeLimit(.minutes(1))) func aCheckpointFreshAtTheMarkIsTakenWhileHolding() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let marked = Fleet.start + 300
  setup.fleet.clock.advance(by: 300)
  await engine.watch()
  setup.fleet.clock.advance(by: -4)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try rosters(checkpointFreshUntil: 0, before: marked, setup.fleet))
  )
  #expect(setup.log.entries("roster_checkpoint_delivery_refused").isEmpty)
  #expect(await engine.heldRoster?.checkpoint != nil)
}

/// A restart keeps the mark: the worker writes it as it watches and at shutdown, so one started again with its
/// clock turned back still judges by it.
@Test(.timeLimit(.minutes(1))) func aRestartedWorkerKeepsItsMark() async throws {
  let setup = try EngineSetup()
  let marked = Fleet.start + 300
  do {
    let first = try setup.engine()
    setup.fleet.clock.advance(by: 300)
    await first.watch()
    await first.shutdown()
  }
  setup.fleet.clock.advance(by: -4)
  let restarted = try setup.engine()
  #expect(
    await restarted.environment.clockGuard.status
      == ClockStatus(state: .holding, highWater: marked, behindSeconds: 4))
  try await setup.heartbeatRound(
    restarted,
    reply: try setup.reply(rosters: try rosters(checkpointFreshUntil: 2, before: marked, setup.fleet)))
  #expect(
    setup.log.entries("roster_checkpoint_delivery_refused").map { $0.metadata["reason"] } == ["expired"])
}

/// A clock stepped back past the limit never stops the worker: it starts behind, with the roster it holds, and its
/// time stays at the mark.
@Test(.timeLimit(.minutes(1))) func aWorkerWhoseClockWasSteppedBackStillStarts() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  try pinNode(in: directory.path)
  try fleet.writeTrustFile(in: directory.path)
  do {
    let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
    #expect(
      try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
        .adopt(fleet.roster.encoded, onto: nil).adopted)
    let clockGuard = try NodeClocks.worker(following: fleet.clock).clockGuard(on: database)
    fleet.clock.advance(by: 600)
    try clockGuard.flush()
  }
  fleet.clock.advance(by: -600)
  let log = CapturedLog()
  let engine = try await WorkerStartup.open(
    stateDirectory: directory.path, coordinator: try CoordinatorAddress(CoordinatorAddress.standard),
    systemReserveBytes: nil, alertThresholds: .standard, limits: .standard,
    detector: FixedCapacityDetector(physicalMemoryBytes: 64 << 30, processorCount: 12, hasGPU: true),
    memory: FakeMemoryWatch(), clocks: .worker(following: fleet.clock), clock: ManualSleepClock(),
    logger: log.logger)
  #expect(
    await engine.environment.clockGuard.status
      == ClockStatus(state: .behind, highWater: Fleet.start + 600, behindSeconds: 600))
  #expect(log.entries("worker_started").first?.metadata["roster_version"] == "1")
  #expect(await engine.heldRosterVersion == 1)
}

// MARK: - Refusing work

/// Moves the worker's system clock `seconds` ahead and, once its guard has read it, back again: the worker is then
/// that far behind its mark.
private func turnBack(_ setup: EngineSetup, _ engine: WorkerEngine, by seconds: TimeInterval) async {
  setup.fleet.clock.advance(by: seconds)
  _ = await engine.environment.clockGuard.status
  setup.fleet.clock.advance(by: -seconds)
}

/// A worker behind its mark claims nothing and heartbeats on, at what its clock reads; once its clock is back at
/// the mark it claims again, with nothing done by hand.
@Test(.timeLimit(.minutes(1))) func aWorkerBehindItsMarkClaimsNothingAndHeartbeatsOn() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  await turnBack(setup, engine, by: 600)
  #expect(await engine.environment.clockGuard.status.state == .behind)
  #expect(try await engine.claim() == .notClaiming)
  #expect(try await heartbeatSignedAt(setup, engine, reply: try setup.reply()) == Fleet.start)
  #expect(!setup.transport.hasPending)

  setup.fleet.clock.advance(by: 600)
  let claim = Task { try await engine.claim() }
  try await setup.transport.next { if case .claim = $0 { return true } else { return false } }.answer(
    .noOffer)
  #expect(try await value(of: claim) == .noOffer)
}

/// A worker behind its mark still reports its metrics, stamped as it signs them, at what its clock reads: a report
/// collected at the mark would be later than it was issued, which the coordinator refuses.
@Test(.timeLimit(.minutes(1))) func aWorkerBehindItsMarkReportsItsMetricsAtWhatItsClockReads() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  await turnBack(setup, engine, by: 600)
  #expect(await engine.environment.clockGuard.status.state == .behind)
  let sent = try await setup.reportRound(engine)
  let issuedAt = try sent.object.header.issuedAt
  let body = try sent.report
  #expect(issuedAt == Fleet.start)
  #expect(body.collectedAt == Fleet.start)
  #expect(body.startedAt == Fleet.start)
  #expect(throws: Never.self) { try body.validated(issuedAt: issuedAt) }
}

/// A claim waiting to be sent again is given up once the clock refuses new work, not sent again.
@Test(.timeLimit(.minutes(1))) func aClaimIsNotSentAgainOnceTheClockRefusesWork() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let claim = Task { try await engine.claim() }
  try await setup.transport.next { if case .claim = $0 { return true } else { return false } }.answer(
    .unreachable)
  await turnBack(setup, engine, by: 600)
  try await setup.advanceSleeper(by: .seconds(3_600))
  #expect(try await value(of: claim) == .notClaiming)
  #expect(!setup.transport.hasPending)
}

/// An offer that reaches a worker behind its mark is refused for the clock: nothing about it is recorded but the
/// refusal, which is signed at what the worker's clock reads and names `clock_refused`, so the coordinator offers the
/// job elsewhere and does not count it toward excluding the node.
@Test(.timeLimit(.minutes(1))) func anOfferIsRefusedForTheClockWhileTheWorkerIsBehind() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  await turnBack(setup, engine, by: 600)
  let replayRecords = try setup.replayRecords()
  #expect(try await engine.admit(offer) == .refused(ResultBody.clockRefusedReason))
  #expect(try setup.attempt(offer.reference) == nil)
  #expect(try setup.replayRecords() == replayRecords)
  #expect(
    setup.log.entries("offer_refused").map(\.metadata) == [
      ["job_id": "\(offer.jobID)", "attempt": "1", "reason": "clock_refused", "detail": "clock_behind"]
    ])
  let result = try await setup.nextResult()
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(body == ResultBody(jobID: offer.jobID, attempt: 1, outcome: .refused, reason: "clock_refused"))
  #expect(try result.object.header.issuedAt == Fleet.start)
}

/// An attempt admitted before the clock went behind is never asked to start: it is refused for the clock, as an
/// offer would be.
@Test(.timeLimit(.minutes(1))) func anAdmittedAttemptIsRefusedNotStartedWhileTheWorkerIsBehind() async throws
{
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  await turnBack(setup, engine, by: 600)
  #expect(try await engine.start(offer.reference) == .refused(ResultBody.clockRefusedReason))
  #expect(try setup.attempt(offer.reference)?.phase == .refusing)
  #expect(try setup.events().contains { $0.event == .refused && $0.reason == "clock_refused" })
  let result = try await setup.nextResult()
  #expect(
    try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
      == ResultBody(jobID: offer.jobID, attempt: 1, outcome: .refused, reason: "clock_refused"))
  result.answer(.accepted)
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
}

/// `jobID`'s cancel by the laptop, issued at `issuedAt`.
private func cancel(_ jobID: String, issuedAt: Int64, _ fleet: Fleet) throws -> Data {
  try fleet.sign(
    .jobCancel, body: try fleet.encode(CancelBody(jobID: jobID)), by: Fleet.laptop, issuedAt: issuedAt,
    lifetime: 300)
}

/// A relayed cancel is checked and obeyed while the worker is behind, at its guarded time, which never goes back:
/// the run stops and its canceled result is delivered. The submitter's clock is not the one turned back.
@Test(.timeLimit(.minutes(1))) func aCancelIsObeyedWhileTheWorkerIsBehind() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  await turnBack(setup, engine, by: 600)
  let relayed = try cancel(offer.jobID, issuedAt: Fleet.start + 600, setup.fleet)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(.canceled, cancel: relayed))
    ]))
  let result = try await setup.nextResult()
  #expect(try StrictJSONBody.decode(ResultBody.self, from: try result.object.body).outcome == .canceled)
  #expect(try setup.attempt(offer.reference)?.cancelHash != nil)
  #expect(setup.log.entries("stop_not_obeyed").isEmpty)
}

/// What the worker already runs goes on while it is behind: the run ends and its result is delivered.
@Test(.timeLimit(.minutes(1))) func aRunningAttemptEndsAndReportsWhileTheWorkerIsBehind() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine, runSeconds: 30)
  await turnBack(setup, engine, by: 600)
  try await setup.advanceSleeper(by: .seconds(30))
  let result = try await setup.nextResult()
  #expect(try StrictJSONBody.decode(ResultBody.self, from: try result.object.body).outcome == .succeeded)
  #expect(try result.object.header.issuedAt == Fleet.start)
  result.answer(.accepted)
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
}

// MARK: - Forward steps

/// No boot clock: a start cannot tell time that passed from a step.
private struct NoBootClock: BootClock {
  func now() -> BootReading? { nil }
}

/// The worker's clocks with a monotonic clock of their own, moved by hand: a move of the fleet's clock that the
/// monotonic clock does not make is a step.
private func steppingClocks(_ fleet: Fleet, monotonic: ManualSleepClock) -> NodeClocks {
  NodeClocks(system: fleet.clock) { store in
    try ClockGuard(
      store: store, system: fleet.clock, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.workerMarkWriteInterval)
  }
}

/// Moves the fleet's clock and the monotonic clock together: time passing.
private func pass(_ seconds: Int64, _ fleet: Fleet, _ monotonic: ManualSleepClock) {
  fleet.clock.advance(by: TimeInterval(seconds))
  monotonic.advance(by: .seconds(seconds))
}

/// A system clock stepped forward is not adopted before it settles: the worker stays on its old timeline and takes
/// no new work, and a replay record lapsed only on the new time is kept. Once the step has held for
/// `clock_step_settle_seconds`, the new time is adopted and the worker takes work again.
@Test(.timeLimit(.minutes(1))) func aWorkerAdoptsAForwardStepOnlyOnceItSettles() async throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let setup = try EngineSetup(fleet, clocks: steppingClocks(fleet, monotonic: monotonic))
  let engine = try await setup.readyEngine()
  let recorded = try setup.replayRecords()
  let clockGuard = await engine.environment.clockGuard
  fleet.clock.advance(by: 3_600)
  #expect(clockGuard.status.state == .unconfirmed)
  #expect(Int64(clockGuard.clock.now().timeIntervalSince1970) == Fleet.start)
  #expect(try await engine.claim() == .notClaiming)
  let offer = try fleet.offer(try fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .refused(ResultBody.clockRefusedReason))

  // A checkpoint on the old timeline is taken, and the insert that keeps it prunes by the old timeline.
  pass(10, fleet, monotonic)
  let checkpoint = try fleet.checkpoint(of: fleet.roster, issuedAt: Fleet.start + 10)
  let signedAt = try await heartbeatSignedAt(
    setup, engine,
    reply: try setup.reply(
      rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: checkpoint)))
  #expect(signedAt == Fleet.start + 3_610)
  #expect(try setup.replayRecords() == recorded + 1)

  pass(ClockGuardSettings.defaults.stepSettleSeconds - 11, fleet, monotonic)
  #expect(clockGuard.status.state == .unconfirmed)
  pass(1, fleet, monotonic)
  #expect(clockGuard.status.state == .ok)
  #expect(Int64(clockGuard.clock.now().timeIntervalSince1970) == fleet.clock.unixSeconds)
  let fresh = try fleet.offer(try fleet.diagnosticSpec())
  #expect(try await engine.admit(fresh) == .admitted)
}

/// While a forward step settles, a relayed cancel valid on the old timeline is obeyed at once; one issued on the new
/// time is not valid yet by the old timeline, so it is held, neither spent nor refused, and obeyed when relayed again
/// once the step settles.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aCancelIsHeldWhileAStepSettlesOnlyWhenNotYetValid(issuedOnTheNewTime: Bool) async throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let setup = try EngineSetup(fleet, clocks: steppingClocks(fleet, monotonic: monotonic))
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  fleet.clock.advance(by: 3_600)
  #expect(await engine.environment.clockGuard.status.state == .unconfirmed)
  let issuedAt = issuedOnTheNewTime ? fleet.clock.unixSeconds : Fleet.start
  let stop = AttemptAnswer(
    reference: offer.reference,
    status: .stop(.canceled, cancel: try cancel(offer.jobID, issuedAt: issuedAt, fleet)))
  try await setup.heartbeatRound(engine, reply: try setup.reply(attempts: [stop]))
  if issuedOnTheNewTime {
    #expect(try setup.attempt(offer.reference)?.phase == .executing)
    #expect(try setup.attempt(offer.reference)?.cancelHash == nil)
    #expect(
      setup.log.entries("stop_not_obeyed").map(\.metadata) == [
        ["job_id": "\(offer.jobID)", "attempt": "1", "reason": "clock_unconfirmed"]
      ])
    #expect(setup.log.entries("cancel_refused").isEmpty)
    pass(ClockGuardSettings.defaults.stepSettleSeconds, fleet, monotonic)
    #expect(await engine.environment.clockGuard.status.state == .ok)
    try await setup.heartbeatRound(engine, reply: try setup.reply(attempts: [stop]))
  }
  let result = try await setup.nextResult()
  #expect(try StrictJSONBody.decode(ResultBody.self, from: try result.object.body).outcome == .canceled)
  #expect(setup.log.entries("cancel_refused").isEmpty)
}

/// The reasons a relayed cancel was refused for, as logged.
private func cancelRefusals(_ setup: EngineSetup) -> [String?] {
  setup.log.entries("cancel_refused").map { $0.metadata["reason"].map { "\($0)" } }
}

/// Only a step settling holds a cancel not yet valid: while the worker is behind, its guarded time is no earlier
/// than true time, so a cancel issued beyond it is refused as at any other time.
@Test(.timeLimit(.minutes(1))) func aCancelNotYetValidIsRefusedWhileTheWorkerIsBehind() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  await turnBack(setup, engine, by: 600)
  #expect(await engine.environment.clockGuard.status.state == .behind)
  let early = try cancel(offer.jobID, issuedAt: Fleet.start + 600 + 3_600, setup.fleet)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(.canceled, cancel: early))
    ]))
  #expect(cancelRefusals(setup) == ["not_yet_valid"])
  #expect(setup.log.entries("stop_not_obeyed").isEmpty)
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
}

/// While a step settles, a cancel that fails for anything but being not yet valid is refused, not held.
@Test(.timeLimit(.minutes(1))) func aCancelFailingOtherwiseIsRefusedWhileAStepSettles() async throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let setup = try EngineSetup(fleet, clocks: steppingClocks(fleet, monotonic: monotonic))
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  fleet.clock.advance(by: 3_600)
  #expect(await engine.environment.clockGuard.status.state == .unconfirmed)
  let expired = try cancel(offer.jobID, issuedAt: Fleet.start - 1_000, fleet)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(.canceled, cancel: expired))
    ]))
  #expect(cancelRefusals(setup) == ["expired"])
  #expect(setup.log.entries("stop_not_obeyed").isEmpty)
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
}

/// While the clock refuses new work the worker makes no prekey: one signed at what its clock reads, ahead of its
/// guarded time while a step settles, would not be current yet, so every maintenance would make another. Once the
/// step settles it makes one.
@Test(.timeLimit(.minutes(1))) func noPrekeyIsMadeWhileAForwardStepSettles() async throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let setup = try EngineSetup(
    fleet, installPrekey: false, clocks: steppingClocks(fleet, monotonic: monotonic))
  let engine = try setup.engine()
  fleet.clock.advance(by: 3_600)
  #expect(await engine.environment.clockGuard.status.state == .unconfirmed)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  for _ in 0..<7 {
    pass(15, fleet, monotonic)
    try await engine.maintainPrekeys()
  }
  #expect(await engine.prekeysHeld == 0)
  #expect(setup.log.entries("prekey_created").isEmpty)
  pass(ClockGuardSettings.defaults.stepSettleSeconds, fleet, monotonic)
  #expect(await engine.environment.clockGuard.status.state == .ok)
  try await engine.maintainPrekeys()
  #expect(await engine.prekeysHeld == 1)
  #expect(await engine.currentPrekey != nil)
}

/// The first start after the clock migration, its system clock past the seeded mark, is unconfirmed: the worker
/// takes no new work until the new time settles, and refuses a checkpoint issued on the new time as not yet valid.
/// Once it settles, the checkpoint relayed again is taken and the worker claims, with nothing done by hand.
@Test(.timeLimit(.minutes(1))) func aWorkerStartingPastItsSeededMarkClaimsOnceItSettles() async throws {
  let setup = try EngineSetup()
  setup.fleet.clock.advance(by: 600)
  let engine = try setup.engine()
  #expect(await engine.environment.clockGuard.status.state == .unconfirmed)
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  #expect(try await engine.claim() == .notClaiming)
  #expect(
    setup.log.entries("roster_checkpoint_delivery_refused").map { $0.metadata["reason"] } == ["not_yet_valid"]
  )
  setup.fleet.clock.advance(by: TimeInterval(ClockGuardSettings.defaults.stepSettleSeconds))
  #expect(await engine.environment.clockGuard.status.state == .ok)
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let claim = Task { try await engine.claim() }
  try await setup.transport.next { if case .claim = $0 { return true } else { return false } }.answer(
    .noOffer)
  #expect(try await value(of: claim) == .noOffer)
}

// MARK: - Logs and alerts

/// A worker that goes behind its mark logs the change and raises `clock_behind` at its next watch, once per
/// episode; its clock back at the mark is logged at info, and a second episode raises it again.
@Test(.timeLimit(.minutes(1))) func aWorkerBehindItsMarkRaisesClockBehindOncePerEpisode() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let marked = Fleet.start + 600
  setup.fleet.clock.advance(by: 600)
  await engine.watch()
  setup.fleet.clock.advance(by: -600)
  await engine.watch()
  await engine.watch()
  #expect(setup.alerts.all == [.clockBehind(behindSeconds: 600, highWater: marked)])
  let changed = setup.log.all.filter { $0.message == "clock_state_changed" }
  #expect(changed.map(\.level) == [.warning])
  #expect(changed.first?.metadata["to"] == "behind")

  setup.fleet.clock.advance(by: 600)
  await engine.watch()
  #expect(setup.log.all.last { $0.message == "clock_state_changed" }?.level == .info)
  setup.fleet.clock.advance(by: -600)
  await engine.watch()
  #expect(
    setup.alerts.all == [
      .clockBehind(behindSeconds: 600, highWater: marked),
      .clockBehind(behindSeconds: 600, highWater: marked),
    ])
}

/// A forward step is logged and raises `clock_stepped_forward` at the worker's next watch, with the step and the
/// settle it waits for.
@Test(.timeLimit(.minutes(1))) func aWorkerRaisesClockSteppedForwardAtItsNextWatch() async throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let setup = try EngineSetup(fleet, clocks: steppingClocks(fleet, monotonic: monotonic))
  let engine = try await setup.readyEngine()
  fleet.clock.advance(by: 3_600)
  await engine.watch()
  #expect(setup.alerts.all == [.clockSteppedForward(stepSeconds: 3_600, settleSeconds: 120)])
  let line = setup.log.all.first { $0.message == "clock_stepped_forward" }
  #expect(line?.level == .warning)
  #expect(line?.metadata["cause"] == "step")
}

/// A worker whose readings run out of tries and recover again and again writes every state change, but logs each
/// kind of change those readings cause once a minute, by its monotonic clock, with how many were left out.
@Test(.timeLimit(.minutes(1))) func aWorkerFlappingOnExhaustedReadingsLogsItsStateChangesOncePerWindow()
  async throws
{
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let reads = StallingClock(fleet.clock) { stall in
    fleet.clock.advance(by: stall)
    monotonic.advance(by: stall)
  }
  let clocks = NodeClocks(system: reads) { store in
    try ClockGuard(
      store: store, system: reads, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.workerMarkWriteInterval)
  }
  let setup = try EngineSetup(fleet, clocks: clocks)
  let engine = try setup.engine()
  let clockGuard = await engine.environment.clockGuard
  func flap(_ times: Int) {
    for _ in 0..<times {
      reads.stall(Array(repeating: .milliseconds(20), count: ClockGuard.readTries), .afterReading)
      _ = clockGuard.clock.now()
      _ = clockGuard.clock.now()
    }
  }
  func changes() -> [[Logger.MetadataValue?]] {
    setup.log.entries("clock_state_changed").map {
      [$0.metadata["from"], $0.metadata["to"], $0.metadata["suppressed"]]
    }
  }
  flap(3)
  await engine.watch()
  #expect(changes() == [["ok", "unconfirmed", "0"], ["unconfirmed", "ok", "0"]])
  #expect(engine.metrics.value(MetricCatalog.clockEventsTotal, ["event": "state_changed"]) == 6)
  monotonic.advance(by: .seconds(60))
  fleet.clock.advance(by: 60)
  flap(1)
  await engine.watch()
  #expect(changes().suffix(2) == [["ok", "unconfirmed", "2"], ["unconfirmed", "ok", "2"]])
  #expect(engine.metrics.value(MetricCatalog.clockEventsTotal, ["event": "state_changed"]) == 8)
}

/// Readings whose every sample stalls past the spread limit are logged in one `clock_read_exhausted` at the worker's
/// next watch, as on the coordinator, and each is counted. They leave the worker `unconfirmed` until the watch's own
/// reading, within the limit, which finds the stalls were time passing: no step is alerted.
@Test(.timeLimit(.minutes(1))) func aWorkerLogsAndCountsAReadingThatRunsOutOfTriesAtItsNextWatch()
  async throws
{
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let reads = StallingClock(fleet.clock) { stall in
    fleet.clock.advance(by: stall)
    monotonic.advance(by: stall)
  }
  let clocks = NodeClocks(system: reads) { store in
    try ClockGuard(
      store: store, system: reads, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.workerMarkWriteInterval)
  }
  let setup = try EngineSetup(fleet, clocks: clocks)
  let engine = try setup.engine()
  let clockGuard = await engine.environment.clockGuard
  reads.stall([.seconds(40), .seconds(20), .seconds(30), .seconds(50)], .afterReading)
  _ = clockGuard.clock.now()
  // A second reading that runs out of tries before the write: its tightest sample is 25 s apart.
  reads.stall([.seconds(25), .seconds(35), .seconds(45), .seconds(55)], .afterReading)
  _ = clockGuard.clock.now()
  #expect(setup.log.entries("clock_read_exhausted").isEmpty)
  await engine.watch()
  let exhausted = setup.log.entries("clock_read_exhausted")
  #expect(exhausted.map(\.level) == [.warning])
  #expect(
    exhausted.first?.metadata == [
      "readings": "2", "max_spread_milliseconds": "25000", "limit_milliseconds": "10", "tries": "4",
    ])
  #expect(
    setup.log.entries("clock_state_changed").map { [$0.metadata["from"], $0.metadata["to"]] } == [
      ["ok", "unconfirmed"], ["unconfirmed", "ok"],
    ])
  #expect(!setup.alerts.all.contains { if case .clockSteppedForward = $0 { true } else { false } })
  #expect(engine.metrics.value(MetricCatalog.clockReadRetriesTotal) == 6)
  #expect(engine.metrics.value(MetricCatalog.clockReadExhaustedTotal) == 2)
  await engine.watch()
  #expect(setup.log.entries("clock_read_exhausted").count == 1)
  #expect(engine.metrics.value(MetricCatalog.clockReadExhaustedTotal) == 2)
}

/// A start logs how far its clock is ahead of the stored mark, and the state it starts in: within the backwards
/// limit it is `ok`; past it, with nothing to tell time that passed from a step, `unconfirmed`, which raises nothing.
@Test(.timeLimit(.minutes(1)), arguments: [(3, "ok"), (30, "unconfirmed")] as [(TimeInterval, String)])
func aWorkerLogsItsClockGapAtStart(ahead: TimeInterval, state: String) throws {
  let setup = try EngineSetup()
  setup.fleet.clock.advance(by: ahead)
  _ = try setup.engine()
  let gap = setup.log.all.first { $0.message == "clock_gap_at_start" }
  #expect(gap?.metadata["gap_seconds"] == "\(Int64(ahead))")
  #expect(gap?.metadata["state"] == "\(state)")
  #expect(setup.alerts.all.isEmpty)
}

/// A clock setting other than its default is logged at start, as every worker setting is.
@Test(.timeLimit(.minutes(1))) func aClockSettingOtherThanItsDefaultIsLoggedAtStart() async throws {
  let fleet = try Fleet()
  var settings = ClockGuardSettings()
  settings.backwardsLimitSeconds = 10
  let clocks = NodeClocks.following(
    fleet.clock, settings: settings, markWriteInterval: ClockGuard.workerMarkWriteInterval)
  let setup = try EngineSetup(fleet, clocks: clocks)
  let engine = try setup.engine()
  let running = Task { try? await engine.run() }
  defer { running.cancel() }
  _ = try await setup.transport.nextHeartbeat()
  let changed = setup.log.all.filter { $0.message == "worker_setting_changed" }.map(\.metadata)
  #expect(changed == [["setting": "clock_backwards_limit_seconds", "value": "10", "default": "5"]])
}
