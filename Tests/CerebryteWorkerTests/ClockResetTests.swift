import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@_spi(Testing) @testable import CerebryteStorage
@testable import CerebryteWorker

// A signed `clock-reset` replaces a mark a clock that ran ahead left in the future (docs/spec/time.md, "Reset"). The
// coordinator only relays it: the worker applies it only once it verifies against the roster it holds and its guard
// takes it.

/// How far ahead the worker's clock ran before it was corrected.
private let excursion: TimeInterval = 3_600

/// A ready worker whose clock ran an hour ahead long enough to write its mark, then was set right: `behind`.
private func behindWorker(_ setup: EngineSetup) async throws -> (engine: WorkerEngine, mark: Int64) {
  let engine = try await setup.readyEngine()
  setup.fleet.clock.advance(by: excursion)
  await engine.watch()
  let mark = setup.fleet.clock.unixSeconds
  setup.fleet.clock.advance(by: -excursion)
  #expect(await engine.environment.clockGuard.status.state == .behind)
  return (engine, mark)
}

/// One heartbeat round whose answer carries `reset`; returns the clock the heartbeat reported.
private func round(_ setup: EngineSetup, _ engine: WorkerEngine, carrying reset: Data) async throws
  -> HeartbeatClock?
{
  let round = Task { try await engine.heartbeat() }
  let request = try await setup.transport.nextHeartbeat()
  let reported = try request.body(HeartbeatBody.self).clock?.guardReport
  request.answer(
    .heartbeat(
      HeartbeatReply(
        attempts: [], maximumClaimWaitSeconds: 25,
        rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: nil),
        prekeyID: setup.prekeyID, clockReset: reset)))
  try await value(of: round)
  return reported
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatReportsTheWorkersClockGuard() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  let request = try await setup.transport.nextHeartbeat()
  #expect(
    try request.body(HeartbeatBody.self).clock?.guardReport
      == HeartbeatClock(state: .ok, highWater: Fleet.start))
  request.answer(.heartbeat(try setup.reply(rosters: try setup.chain())))
  try await value(of: round)
}

/// A reset relayed in a heartbeat's answer, signed as a roster is, naming this node and its mark, is applied: the
/// mark is the system clock again, the next heartbeat reports it, and the reset is raised and counted.
@Test(.timeLimit(.minutes(1))) func aRelayedResetForThisNodesMarkIsApplied() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let reset = try setup.fleet.clockReset(for: Fleet.mac, replaces: mark)
  #expect(try await round(setup, engine, carrying: reset) == HeartbeatClock(state: .behind, highWater: mark))
  // Its quarantine is carried out at once.
  let status = await engine.environment.clockGuard.status
  #expect(status.highWater == Fleet.start)
  #expect(status.state == .ok)
  #expect(
    setup.alerts.all.last
      == .clockResetApplied(
        replacedHighWater: mark, highWater: Fleet.start,
        resetHash: try SignedObject(parsing: reset).contentHash.lowercaseHex))
  #expect(engine.metrics.value(MetricCatalogue.clockResetAppliedTotal) == 1)
  #expect(engine.metrics.value(MetricCatalogue.clockEventsTotal, ["event": "reset_applied"]) == 1)
  #expect(engine.metrics.value(MetricCatalogue.clockHighWaterTimestampSeconds) == Double(Fleet.start))
  #expect(engine.metrics.value(MetricCatalogue.clockEventsTotal, ["event": "quarantine_completed"]) == 1)
  #expect(engine.metrics.value(MetricCatalogue.clockState, ["state": "ok"]) == 1)
  #expect(setup.log.entries("development_key_accepted").map { $0.metadata["object_type"] } == ["clock-reset"])
  // The next heartbeat names it, so the coordinator takes it though it is older than the last one taken.
  let next = try await round(setup, engine, carrying: reset)
  #expect(
    next
      == HeartbeatClock(
        state: .ok, highWater: Fleet.start, appliedReset: try SignedObject(parsing: reset).contentHash))
}

/// A heartbeat refused `stale_heartbeat` with a reset is sent again at once once the reset is applied, reporting
/// the new mark.
@Test(.timeLimit(.minutes(1))) func aResetCarriedByAStaleHeartbeatRefusalIsAppliedAndTheHeartbeatSentAgain()
  async throws
{
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let round = Task { try await engine.heartbeat() }
  let refused = try await setup.transport.nextHeartbeat()
  let reset = try setup.fleet.clockReset(for: Fleet.mac, replaces: mark)
  refused.answer(
    .refused(
      CoordinatorProblem(
        status: 409, reason: "stale_heartbeat",
        rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: nil), clockReset: reset)))
  let again = try await setup.transport.nextHeartbeat()
  #expect(
    try again.body(HeartbeatBody.self).clock?.guardReport
      == HeartbeatClock(
        state: .ok, highWater: Fleet.start, appliedReset: try SignedObject(parsing: reset).contentHash))
  again.answer(.heartbeat(try setup.reply()))
  try await value(of: round)
}

/// Each reset the worker's checks refuse leaves the mark as it was, raises nothing, and is logged and counted once
/// however often it is relayed.
@Test(.timeLimit(.minutes(1))) func aResetThatFailsAnyCheckIsRefusedAndLoggedOnce() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let fleet = setup.fleet
  let body = try fleet.encode(ClockResetBody(nodeID: Fleet.mac, replacesHighWater: mark, reason: "corrected"))
  let refusals: [(Data, String)] = [
    (
      try fleet.sign(.clockReset, body: body, by: Fleet.laptop, lifetime: 300, audience: "fleet"),
      "signers_not_authorized"
    ),
    (try fleet.clockReset(for: Fleet.otherMac, replaces: mark), "other_node"),
    (try fleet.clockReset(for: Fleet.mac, replaces: mark - 1), "mark_mismatch"),
    (try fleet.clockReset(for: Fleet.mac, replaces: mark, issuedAt: Fleet.start + 6), "clock_disagrees"),
    (try fleet.clockReset(for: Fleet.mac, replaces: mark, issuedAt: Fleet.start - 301), "expired"),
    (Data("not a signed object".utf8), "malformed"),
  ]
  for (reset, _) in refusals {
    _ = try await round(setup, engine, carrying: reset)
    _ = try await round(setup, engine, carrying: reset)
  }
  #expect(
    setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == refusals.map { .string($0.1) })
  #expect(engine.metrics.series(MetricCatalogue.clockResetRefusedTotal).values.reduce(0, +) == 6)
  #expect(await engine.environment.clockGuard.status.highWater == mark)
  #expect(!setup.alerts.all.contains { if case .clockResetApplied = $0 { true } else { false } })
}

/// A worker not `behind` its mark applies no reset, and one applied is never applied twice.
@Test(.timeLimit(.minutes(1))) func aResetIsAppliedOnlyWhileBehindAndOnlyOnce() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let early = try setup.fleet.clockReset(for: Fleet.mac, replaces: Fleet.start)
  _ = try await round(setup, engine, carrying: early)
  #expect(setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == ["not_behind"])

  setup.fleet.clock.advance(by: excursion)
  await engine.watch()
  let mark = setup.fleet.clock.unixSeconds
  setup.fleet.clock.advance(by: -excursion)
  let reset = try setup.fleet.clockReset(for: Fleet.mac, replaces: mark)
  _ = try await round(setup, engine, carrying: reset)
  // The same reset again once the clock is ahead again: the mark it names is no longer this node's. One that
  // came back to it exactly is refused by the reset's content hash (CerebryteStorageTests).
  setup.fleet.clock.advance(by: excursion)
  await engine.watch()
  setup.fleet.clock.advance(by: -excursion)
  _ = try await round(setup, engine, carrying: reset)
  #expect(
    setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == ["not_behind", "mark_mismatch"])
  #expect(engine.metrics.value(MetricCatalogue.clockResetAppliedTotal) == 1)
}

/// Under production trust a reset needs a vault node's identity key with a console's presence key, as a roster does.
@Test(.timeLimit(.minutes(1))) func underProductionTrustAResetIsSignedAsARosterIs() async throws {
  let setup = try EngineSetup(try Fleet(trust: .production))
  let (engine, mark) = try await behindWorker(setup)
  let fleet = setup.fleet
  let body = try fleet.encode(ClockResetBody(nodeID: Fleet.mac, replacesHighWater: mark, reason: "corrected"))
  let vaultAlone = try fleet.sign(.clockReset, body: body, by: Fleet.vault, lifetime: 300, audience: "fleet")
  _ = try await round(setup, engine, carrying: vaultAlone)
  #expect(
    setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == ["signers_not_authorized"])
  _ = try await round(setup, engine, carrying: try fleet.clockReset(for: Fleet.mac, replaces: mark))
  #expect(await engine.environment.clockGuard.status.highWater == Fleet.start)
  #expect(setup.log.entries("development_key_accepted").isEmpty)
}

// MARK: Handed over

/// A reset handed over in the state directory, for a worker that cannot reach a coordinator, is taken up at the
/// worker's next check, removed, and applied as one relayed.
@Test(.timeLimit(.minutes(1))) func aResetHandedOverIsTakenUpAtTheNextCheckAndApplied() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))
  #expect(handoff.isWaiting)
  #expect(throws: ClockResetHandoffError.waiting) {
    try handoff.handOff(try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))
  }
  await engine.watch()
  #expect(!handoff.isWaiting)
  #expect(await engine.environment.clockGuard.status.highWater == Fleet.start)
  #expect(engine.metrics.value(MetricCatalogue.clockResetAppliedTotal) == 1)
}

/// What the worker refuses of a reset handed over is logged with its source; a file larger than any reset is
/// removed unread.
@Test(.timeLimit(.minutes(1))) func aResetHandedOverIsCheckedAsOneRelayed() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(try setup.fleet.clockReset(for: Fleet.otherMac, replaces: mark))
  await engine.watch()
  // Refused for good: removed.
  #expect(!handoff.isWaiting)
  // One byte more than the 64 KiB docs/spec/time.md allows.
  try handoff.handOff(Data(repeating: 0x7b, count: (64 << 10) + 1))
  await engine.watch()
  #expect(!handoff.isWaiting)
  let refused = setup.log.entries("clock_reset_refused").map(\.metadata)
  #expect(refused.map { $0["reason"] } == ["other_node", "too_large"])
  #expect(refused.map { $0["source"] } == ["handoff", "handoff"])
  #expect(await engine.environment.clockGuard.status.highWater == mark)
}

/// A worker that has adopted no roster yet, its clock behind: a reset handed to it is refused `roster_unavailable`,
/// which passes once a roster arrives.
private func behindWithoutARoster(_ setup: EngineSetup) async throws -> (engine: WorkerEngine, mark: Int64) {
  let engine = try setup.engine()
  setup.fleet.clock.advance(by: excursion)
  await engine.watch()
  let mark = setup.fleet.clock.unixSeconds
  setup.fleet.clock.advance(by: -excursion)
  #expect(await engine.environment.clockGuard.status.state == .behind)
  return (engine, mark)
}

/// A reset refused for a reason that passes by itself is kept, refused once in the log, and tried again at each
/// check: a refusal at start, before the roster arrives, does not use up the operator's copy.
@Test(.timeLimit(.minutes(1))) func aResetHandedOverRefusedForAPassingReasonIsKeptUntilItApplies()
  async throws
{
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWithoutARoster(setup)
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))
  await engine.watch()
  await engine.watch()
  #expect(handoff.isWaiting)
  #expect(setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == ["roster_unavailable"])
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  await engine.watch()
  #expect(!handoff.isWaiting)
  #expect(await engine.environment.clockGuard.status.highWater == Fleet.start)
}

/// A reset kept for a passing refusal is removed once it has expired by the worker's clock, refused `expired`.
@Test(.timeLimit(.minutes(1))) func aResetKeptForAPassingRefusalIsRemovedOnceExpired() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWithoutARoster(setup)
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))
  await engine.watch()
  setup.fleet.clock.advance(by: 300)
  await engine.watch()
  #expect(handoff.isWaiting)
  setup.fleet.clock.advance(by: 1)
  await engine.watch()
  #expect(!handoff.isWaiting)
  #expect(
    setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == [
      "roster_unavailable", "expired",
    ])
}

/// A file beside the hand-over, last written `age` seconds before the worker's clock now.
private func leftover(_ setup: EngineSetup, named prefix: String, age: Int64) throws -> String {
  let path = "\(setup.stateDirectory.path)/.\(prefix).\(UUID().uuidString).tmp"
  #expect(FileManager.default.createFile(atPath: path, contents: Data("partial".utf8)))
  let written = Date(timeIntervalSince1970: TimeInterval(setup.fleet.clock.unixSeconds - age))
  try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: path)
  return path
}

/// What a hand-over that a crash interrupted left beside the file is removed as the worker starts, once it is a
/// minute old: a younger one may be a hand-over still being written. A reset waiting is not removed.
@Test(.timeLimit(.minutes(1))) func whatAnInterruptedHandOverLeftIsRemovedAtStart() throws {
  let setup = try EngineSetup()
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(Data("reset".utf8))
  let interrupted = try leftover(setup, named: ClockResetHandoff.name, age: 60)
  let beingWritten = try leftover(setup, named: ClockResetHandoff.name, age: 59)
  let other = try leftover(setup, named: "other", age: 3_600)
  _ = try setup.engine()
  #expect(!FileManager.default.fileExists(atPath: interrupted))
  #expect(FileManager.default.fileExists(atPath: beingWritten))
  #expect(FileManager.default.fileExists(atPath: other))
  #expect(handoff.isWaiting)
}

/// A reset refused because the worker's clock does not agree with it yet is kept: the operator corrects the clock
/// first, and a reset handed over before that is applied once it agrees.
@Test(.timeLimit(.minutes(1))) func aResetHandedOverBeforeTheClockAgreesIsKeptUntilItDoes() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(
    try setup.fleet.clockReset(for: Fleet.mac, replaces: mark, issuedAt: setup.fleet.clock.unixSeconds + 60))
  await engine.watch()
  #expect(handoff.isWaiting)
  #expect(setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] } == ["clock_disagrees"])
  setup.fleet.clock.advance(by: 60)
  await engine.watch()
  #expect(!handoff.isWaiting)
  #expect(await engine.environment.clockGuard.status.highWater < mark)
}

/// The worker removes the reset it read and no other: one handed over in its place since is left waiting.
@Test(.timeLimit(.minutes(1))) func aResetHandedOverSinceTheWorkerReadOneIsNotRemoved() throws {
  let directory = try TemporaryDirectory()
  let handoff = ClockResetHandoff(stateDirectory: directory.path)
  try handoff.handOff(Data("first".utf8))
  let first = try #require(try handoff.read())
  #expect(unlink(handoff.path) == 0)
  try handoff.handOff(Data("second".utf8))
  try handoff.remove(first)
  #expect(try handoff.read()?.object == Data("second".utf8))
  let second = try #require(try handoff.read())
  try handoff.remove(second)
  #expect(!handoff.isWaiting)
}

/// A file another user could have written is never taken up: it is logged once and left for the operator.
@Test(.timeLimit(.minutes(1))) func aResetHandedOverThatOthersCouldWriteIsLeftAlone() async throws {
  let setup = try EngineSetup()
  let (engine, mark) = try await behindWorker(setup)
  let handoff = ClockResetHandoff(stateDirectory: setup.stateDirectory.path)
  try handoff.handOff(try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))
  #expect(chmod("\(setup.stateDirectory.path)/\(ClockResetHandoff.name)", 0o666) == 0)
  await engine.watch()
  await engine.watch()
  #expect(handoff.isWaiting)
  let unreadable = setup.log.entries("clock_reset_handoff_unreadable").map(\.metadata)
  #expect(unreadable.count == 1)
  #expect(unreadable.first?["reason"] == "insecure_permissions")
  #expect(unreadable.first?["path"] == "\(setup.stateDirectory.path)/\(ClockResetHandoff.name)")
  #expect(await engine.environment.clockGuard.status.highWater == mark)
}

/// Waiting for the worker to take a reset up ends once it is gone, or at the wait's end.
@Test(.timeLimit(.minutes(1))) func handingOverWaitsForTheWorkerToTakeTheResetUp() async throws {
  let directory = try TemporaryDirectory()
  let handoff = ClockResetHandoff(stateDirectory: directory.path)
  try handoff.handOff(Data("reset".utf8))
  let clock = ManualSleepClock()
  let waiting = Task {
    await handoff.awaitTakenUp(within: .seconds(1), polling: .milliseconds(250), clock: clock)
  }
  try await eventually { clock.sleeperCount > 0 }
  clock.advance(by: .seconds(2))
  #expect(await waiting.value == false)
  let waited = try #require(try handoff.read())
  #expect(waited.object == Data("reset".utf8))
  try handoff.remove(waited)
  #expect(await handoff.awaitTakenUp(within: .seconds(1), polling: .milliseconds(250), clock: clock))
}

/// A worker that started while its clock ran ahead reported its start at that time. Once a reset sets its clock back
/// before that start, its reports begin a new run at the new time, so each stays valid: `collected_at` is never
/// before `started_at`.
@Test(.timeLimit(.minutes(1))) func aWorkerStartedAheadReportsANewRunAfterItsReset() async throws {
  let setup = try EngineSetup()
  setup.fleet.clock.advance(by: excursion)
  let engine = try await setup.readyEngine()
  let ahead = try await setup.reportRound(engine).report
  await engine.watch()
  setup.fleet.clock.advance(by: 130)
  await engine.watch()
  let mark = setup.fleet.clock.unixSeconds
  setup.fleet.clock.advance(by: -excursion - 130)
  _ = try await round(setup, engine, carrying: try setup.fleet.clockReset(for: Fleet.mac, replaces: mark))
  #expect(await engine.environment.clockGuard.status.highWater < mark)
  setup.fleet.clock.advance(by: 30)
  let sent = try await setup.reportRound(engine)
  let report = try sent.report
  #expect(throws: Never.self) { try report.validated(issuedAt: try sent.object.header.issuedAt) }
  #expect(report.runID != ahead.runID)
  #expect(report.sequence == 1)
  #expect(report.startedAt == report.collectedAt)
  setup.fleet.clock.advance(by: 30)
  let next = try await setup.reportRound(engine).report
  #expect(next.runID == report.runID)
  #expect(next.sequence == 2)
  #expect(next.startedAt == report.startedAt)
}

/// So does any clock set back before the worker's start, a forward step undone among them; a clock set back that
/// stays past the start keeps the run.
@Test(.timeLimit(.minutes(1)), arguments: [(-excursion, true), (-60, false)] as [(TimeInterval, Bool)])
func aClockSetBackBeforeTheStartBeginsANewReportRun(by back: TimeInterval, newRun: Bool) async throws {
  let setup = try EngineSetup()
  setup.fleet.clock.advance(by: excursion)
  let engine = try await setup.readyEngine()
  setup.fleet.clock.advance(by: 120)
  let first = try await setup.reportRound(engine).report
  setup.fleet.clock.advance(by: back)
  let sent = try await setup.reportRound(engine)
  let report = try sent.report
  #expect(throws: Never.self) { try report.validated(issuedAt: try sent.object.header.issuedAt) }
  #expect((report.runID != first.runID) == newRun)
  #expect(report.sequence == (newRun ? 1 : 2))
}

/// The worker agrees to a reset only while it is issued no further ahead of its system clock than its own refuse
/// limit, `clock_offset_refuse_milliseconds`, held to the backwards limit: one 4 s ahead is refused
/// `clock_disagrees` at a 3 s limit and applied at the 5 s default. The coordinator's word cannot widen it. This
/// worker's clock ran ahead and was set back on purpose.
@Test(.timeLimit(.minutes(1)), arguments: [(3_000, false), (5_000, true)] as [(Int64, Bool)])
func aResetMustAgreeWithTheWorkersClockWithinItsRefuseLimit(refuse: Int64, applies: Bool) async throws {
  let setup = try EngineSetup(limits: try WorkerLimits(clockOffsetRefuseMilliseconds: refuse))
  let (engine, mark) = try await behindWorker(setup)
  let reset = try setup.fleet.clockReset(
    for: Fleet.mac, replaces: mark, issuedAt: setup.fleet.clock.unixSeconds + 4)
  _ = try await round(setup, engine, carrying: reset)
  let refusals = setup.log.entries("clock_reset_refused").map { $0.metadata["reason"] }
  #expect(refusals == (applies ? [] : ["clock_disagrees"]))
  let highWater = await engine.environment.clockGuard.status.highWater
  #expect(applies ? highWater < mark : highWater == mark)
}
