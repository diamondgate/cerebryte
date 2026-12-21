import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@_spi(Testing) @testable import CerebryteStorage
@testable import CerebryteWorker

// A reset lowers the mark, and a clock that ran ahead pruned replay records of objects still fresh in true time. The
// worker's quarantine (docs/spec/time.md, "Quarantine") deletes every prekey no attempt not yet ended was sealed to
// and drops a checkpoint dated ahead of the new time, then takes work again with a new prekey.

/// How far ahead the worker's clock ran before it was corrected.
private let excursion: TimeInterval = 3_600

/// Runs the worker's clock `ahead` seconds ahead until its mark is written, then back: `behind`. Returns the mark.
private func runAhead(
  _ setup: EngineSetup, _ engine: WorkerEngine, by ahead: TimeInterval = excursion,
  during: () async throws -> Void = {}
) async throws -> Int64 {
  setup.fleet.clock.advance(by: ahead)
  await engine.watch()
  try await during()
  let mark = setup.fleet.clock.unixSeconds
  setup.fleet.clock.advance(by: -ahead)
  return mark
}

/// One heartbeat round whose answer carries a reset of `mark`, answering each listed attempt `started`.
private func reset(_ mark: Int64, _ setup: EngineSetup, _ engine: WorkerEngine) async throws {
  let round = Task { try await engine.heartbeat() }
  let request = try await setup.transport.nextHeartbeat()
  let listed = try request.body(HeartbeatBody.self).running
  request.answer(
    .heartbeat(
      HeartbeatReply(
        attempts: listed.map { AttemptAnswer(reference: $0, status: .started) }, maximumClaimWaitSeconds: 25,
        rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: nil), prekeyID: setup.prekeyID,
        clockReset: try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))))
  try await value(of: round)
}

/// Every prekey is deleted, so a job sealed before the reset no longer opens here; a new prekey is made and
/// published, and the worker takes work again.
@Test(.timeLimit(.minutes(1))) func theQuarantineDeletesThePrekeysAndPublishesANewOne() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let sealedBefore = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  let mark = try await runAhead(setup, engine)
  try await reset(mark, setup, engine)
  #expect(await engine.environment.clockGuard.status.state == .ok)
  #expect(await engine.prekeyKey(setup.prekeyID) == nil)
  #expect(!FileManager.default.fileExists(atPath: setup.prekeyFiles.path(of: setup.prekeyID)))
  #expect(setup.log.entries("prekey_deleted").map { $0.metadata["cause"] } == ["clock_reset"])
  let published = try await setup.transport.next { if case .publishPrekey = $0 { true } else { false } }
  #expect(try published.object.header.uniqueID != setup.prekeyID)
  #expect(await engine.prekeysHeld == 1)
  #expect(try await engine.admit(sealedBefore) == .refused("prekey_not_held"))
  let events = try setup.database.withConnection { connection in
    try connection.rows("SELECT event FROM clock_events ORDER BY sequence DESC LIMIT 2") { try $0.text(0) }
  }
  #expect(events == ["quarantine_completed", "reset_applied"])
}

/// The prekey an attempt still running was sealed to is kept, so its payload still opens after a restart.
@Test(.timeLimit(.minutes(1))) func theQuarantineKeepsThePrekeyARunningAttemptWasSealedTo() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  _ = try await setup.running(on: engine)
  let mark = try await runAhead(setup, engine)
  try await reset(mark, setup, engine)
  #expect(await engine.environment.clockGuard.status.state == .ok)
  #expect(await engine.prekeyKey(setup.prekeyID) != nil)
  #expect(setup.log.entries("prekey_deleted").isEmpty)
}

/// A checkpoint adopted while the clock was ahead, dated ahead of the new time, is dropped; the roster stays held,
/// and the same checkpoint delivered again is refused until it is valid.
@Test(.timeLimit(.minutes(1))) func theQuarantineDropsACheckpointDatedAhead() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  var ahead: Data?
  let mark = try await runAhead(setup, engine) {
    let checkpoint = try setup.fleet.checkpoint(of: setup.fleet.roster)
    ahead = checkpoint
    try await setup.heartbeatRound(
      engine,
      reply: try setup.reply(rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: checkpoint))
    )
  }
  #expect(await engine.heldRoster?.checkpoint?.issuedAt == mark)
  try await reset(mark, setup, engine)
  #expect(await engine.heldRoster?.checkpoint == nil)
  #expect(await engine.heldRosterVersion == 1)
  let dropped = setup.log.entries("dated_ahead_dropped").map(\.metadata)
  #expect(dropped.map { $0["object_type"] } == ["roster-checkpoint"])
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: ahead)))
  #expect(await engine.heldRoster?.checkpoint == nil)
}

/// A checkpoint adopted ahead of the new time by no more than the clock tolerance is valid there, and kept.
@Test(.timeLimit(.minutes(1))) func theQuarantineKeepsACheckpointWithinTheTolerance() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let mark = try await runAhead(setup, engine, by: TimeInterval(SignedObjectVerifier.clockTolerance)) {
    try await setup.heartbeatRound(
      engine,
      reply: try setup.reply(
        rosters: DeliveredRosters(
          rosters: [], rosterVersion: 1, checkpoint: try setup.fleet.checkpoint(of: setup.fleet.roster))))
  }
  try await reset(mark, setup, engine)
  #expect(await engine.environment.clockGuard.status.state == .ok)
  #expect(await engine.heldRoster?.checkpoint?.issuedAt == mark)
  #expect(setup.log.entries("dated_ahead_dropped").isEmpty)
}

/// A quarantine a stopped worker left pending, such as one applied by hand before it started, is carried out at
/// its first check.
@Test(.timeLimit(.minutes(1))) func aQuarantineLeftPendingIsCarriedOutAtTheNextStart() async throws {
  let setup = try EngineSetup()
  let first = try await setup.readyEngine()
  let mark = try await runAhead(setup, first)
  await first.shutdown()
  let clockGuard = try setup.clocks.clockGuard(on: setup.database)
  let verified = try ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: setup.fleet.fleetTrust.rosters, clock: clockGuard.clock
  ).verify(
    try setup.fleet.clockReset(for: Fleet.mac, replaces: mark), current: setup.fleet.roster,
    highestEpochSeen: 1)
  try clockGuard.applyReset(ClockReset(verified), nodeID: Fleet.mac, agreementLimit: .seconds(5))

  let restarted = try setup.engine()
  #expect(await restarted.environment.clockGuard.status.state == .quarantined)
  await restarted.watch()
  #expect(await restarted.environment.clockGuard.status.state == .ok)
  #expect(await restarted.prekeyKey(setup.prekeyID) == nil)
}

/// A second copy of what the worker took before the excursion changes nothing: the roster chain holds the roster,
/// and the reset itself names a mark that is no longer the node's.
@Test(.timeLimit(.minutes(1))) func whatTheWorkerTookBeforeAResetChangesNothingAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let mark = try await runAhead(setup, engine)
  try await reset(mark, setup, engine)
  try setup.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  #expect(setup.log.entries("roster_adopted").count == 1)
  _ = try await runAhead(setup, engine)
  try await reset(mark, setup, engine)
  #expect(setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == ["mark_mismatch"])
}
