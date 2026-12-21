import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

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
