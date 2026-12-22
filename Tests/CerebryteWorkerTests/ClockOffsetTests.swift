import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage
@testable import CerebryteWorker

// The worker measures its clock against the coordinator's from each heartbeat's answer, and echoes the times of the
// last one in its next heartbeat, so the coordinator can measure it too (docs/spec/time.md, "Measurement").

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

/// A worker whose monotonic clock the test moves by hand.
private struct MeasuringWorker {
  let setup: EngineSetup
  let monotonic = ManualSleepClock()
  let engine: WorkerEngine

  init(limits: WorkerLimits = .standard) throws {
    let fleet = try Fleet()
    fleet.clock.advance(by: 0.25)
    setup = try EngineSetup(fleet, limits: limits, clocks: steppingClocks(fleet, monotonic: monotonic))
    engine = try setup.engine()
  }

  var metrics: MetricRegistry { engine.metrics }

  /// Time passes, by the system clock and the monotonic clock alike.
  func pass(seconds: Int64) {
    setup.fleet.clock.advance(by: TimeInterval(seconds))
    monotonic.advance(by: .seconds(seconds))
  }

  /// One heartbeat round: the clock it reported, and its header's issued_at. The answer comes `wait` after it was
  /// signed by the monotonic clock, `answer` given the heartbeat's clock.
  @discardableResult
  func round(
    wait: Duration = .milliseconds(40), _ answer: (HeartbeatClock) throws -> CoordinatorAnswer
  ) async throws -> (clock: HeartbeatClock, issuedAt: Int64) {
    let engine = engine
    let round = Task { try await engine.heartbeat() }
    let request = try await setup.transport.nextHeartbeat()
    let clock = try #require(try request.body(HeartbeatBody.self).clock)
    monotonic.advance(by: wait)
    request.answer(try answer(clock))
    try await value(of: round)
    return (clock, try request.object.header.issuedAt)
  }

  /// The coordinator's answer with its times: `behind` its clock behind the worker's, received `delay` after the
  /// heartbeat was signed, and held for `hold`; with the node's clock `standing` as the coordinator reports it.
  func reply(
    to clock: HeartbeatClock, behind: Int64 = 2_000, delay: Int64 = 10, hold: Int64 = 5,
    standing: ReportedClockStanding? = nil
  ) throws -> CoordinatorAnswer {
    let received = (clock.sentAtMilliseconds ?? 0) - behind + delay
    return .heartbeat(
      try setup.reply(
        rosters: try setup.chain(), clock: CoordinatorTimes(receivedAt: received, repliedAt: received + hold),
        clockStanding: standing))
  }

  /// A claim the worker sends, answered with no offer.
  func claimSent() async throws -> ClaimOutcome {
    let engine = engine
    let claiming = Task { try await engine.claim() }
    try await setup.transport.next { if case .claim = $0 { true } else { false } }.answer(.noOffer)
    return try await value(of: claiming)
  }
}

/// A node 2 s ahead, its answer 40 ms after it signed, the coordinator receiving it 10 ms after and holding it 5 ms:
/// the worker has the coordinator's clock less its own within the exchange's bounds, however its system clock was
/// stepped meanwhile, and its next heartbeat echoes when it signed and when the answer came.
@Test(.timeLimit(.minutes(1))) func aHeartbeatSaysWhenItWasSignedAndTheNextEchoesItsAnswer() async throws {
  let worker = try MeasuringWorker()
  let first = try await worker.round { clock in
    worker.setup.fleet.clock.advance(by: -3)
    return try worker.reply(to: clock)
  }
  let sentAt = try #require(first.clock.sentAtMilliseconds)
  #expect(sentAt == Fleet.start * 1_000 + 250)
  #expect(wholeSeconds(milliseconds: sentAt) == first.issuedAt)
  #expect(first.clock.lastExchange == nil)
  // Bounds 1 989 and 2 026: the estimate 2 007.5 ms, within 18.5 ms and the drift in the 40 ms and 37 ms width
  // since it was signed, 500 ppm, 39 µs rounded up; and the round trip 35 ms.
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == -2.0075)
  let bound = try #require(worker.metrics.value(MetricCatalogue.clockOffsetBoundSeconds))
  #expect(abs(bound - 0.018539) < 1e-9)
  #expect(worker.metrics.value(MetricCatalogue.clockRoundTripSeconds) == 0.035)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 1)
  let second = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(
    second.clock.lastExchange
      == HeartbeatExchange(sentAtMilliseconds: sentAt, receivedAtMilliseconds: sentAt + 40))
  #expect(second.clock.sentAtMilliseconds.map { wholeSeconds(milliseconds: $0) } == second.issuedAt)
}

/// A refusal with the coordinator's times measures the clock as an answer does: a node set back can still measure.
/// It is not echoed: the coordinator holds the times only of a heartbeat it took, so the next heartbeat echoes the
/// last one answered.
@Test(.timeLimit(.minutes(1))) func aRefusalWithTheCoordinatorsTimesIsMeasuredButNotEchoed() async throws {
  let worker = try MeasuringWorker()
  let first = try await worker.round { clock in try worker.reply(to: clock) }
  let sentAt = try #require(first.clock.sentAtMilliseconds)
  worker.pass(seconds: 15)
  try await worker.round { clock in
    let received = (clock.sentAtMilliseconds ?? 0) - 2_000 + 10
    return .refused(
      CoordinatorProblem(
        status: 409, reason: "stale_heartbeat",
        rosters: DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: nil),
        clock: CoordinatorTimes(receivedAt: received, repliedAt: received + 5)))
  }
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 2)
  worker.pass(seconds: 15)
  let next = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(
    next.clock.lastExchange
      == HeartbeatExchange(sentAtMilliseconds: sentAt, receivedAtMilliseconds: sentAt + 40))
}

/// A heartbeat refused `roster_changed`, then sent again and taken, but whose answer is lost: the next heartbeat
/// echoes the last answer to a heartbeat taken, not the refusal, so the coordinator, which holds the times of the
/// one sent again, completes no exchange from times of two answers.
@Test(.timeLimit(.minutes(1))) func aLostAnswerToAHeartbeatSentAgainLeavesTheEchoAsItWas() async throws {
  let worker = try MeasuringWorker()
  let first = try await worker.round { clock in try worker.reply(to: clock) }
  let firstSentAt = try #require(first.clock.sentAtMilliseconds)
  worker.pass(seconds: 15)
  let engine = worker.engine
  let round = Task { try await engine.heartbeat() }
  let refused = try await worker.setup.transport.nextHeartbeat()
  let sentAt = try #require(try refused.body(HeartbeatBody.self).clock?.sentAtMilliseconds)
  worker.monotonic.advance(by: .milliseconds(20))
  refused.answer(
    .refused(
      CoordinatorProblem(
        status: 409, reason: "roster_changed", rosters: try worker.setup.chain(),
        clock: CoordinatorTimes(receivedAt: sentAt - 2_000 + 5, repliedAt: sentAt - 2_000 + 6))))
  try await worker.setup.advanceSleeper(by: .seconds(60))
  let again = try await worker.setup.transport.nextHeartbeat()
  #expect(again.request.object == refused.request.object)
  again.answer(.unreachable)
  try await worker.setup.advanceSleeper(by: .seconds(60))
  let next = try await worker.setup.transport.nextHeartbeat()
  let echoed = try next.body(HeartbeatBody.self).clock?.lastExchange
  #expect(
    echoed == HeartbeatExchange(sentAtMilliseconds: firstSentAt, receivedAtMilliseconds: firstSentAt + 40))
  next.answer(try worker.reply(to: try #require(try next.body(HeartbeatBody.self).clock)))
  try await value(of: round)
}

/// An answer the coordinator could not have given, holding the heartbeat longer than the worker waited for it, or
/// with times no clock reads, is discarded and counted, and leaves no estimate; the next heartbeat still echoes it,
/// so the coordinator discards it too.
@Test(.timeLimit(.minutes(1))) func anImpossibleAnswerIsDiscardedAndCounted() async throws {
  let worker = try MeasuringWorker()
  try await worker.round { clock in try worker.reply(to: clock, hold: 100) }
  try await worker.round { _ in
    .heartbeat(
      try worker.setup.reply(clock: CoordinatorTimes(receivedAt: .min, repliedAt: .max)))
  }
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "discarded"]) == 2)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == nil)
  let next = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(next.clock.lastExchange != nil)
}

/// An answer without the coordinator's times measures nothing and leaves the last exchange to echo.
@Test(.timeLimit(.minutes(1))) func anAnswerWithoutTimesLeavesTheLastExchange() async throws {
  let worker = try MeasuringWorker()
  let first = try await worker.round { clock in try worker.reply(to: clock) }
  let second = try await worker.round { _ in .heartbeat(try worker.setup.reply(clock: .some(nil))) }
  let third = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(second.clock.lastExchange == third.clock.lastExchange)
  #expect(third.clock.lastExchange?.sentAtMilliseconds == first.clock.sentAtMilliseconds)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 2)
}

/// A heartbeat sent again after `roster_changed` is the same bytes, so its exchange is measured from when it was
/// first signed.
@Test(.timeLimit(.minutes(1))) func aHeartbeatSentAgainIsMeasuredFromItsSigning() async throws {
  let worker = try MeasuringWorker()
  let engine = worker.engine
  let round = Task { try await engine.heartbeat() }
  let refused = try await worker.setup.transport.nextHeartbeat()
  let sentAt = try #require(try refused.body(HeartbeatBody.self).clock?.sentAtMilliseconds)
  worker.monotonic.advance(by: .milliseconds(20))
  refused.answer(
    .refused(
      CoordinatorProblem(
        status: 409, reason: "roster_changed", rosters: try worker.setup.chain(),
        clock: CoordinatorTimes(receivedAt: sentAt + 5, repliedAt: sentAt + 6))))
  try await worker.setup.advanceSleeper(by: .seconds(60))
  let again = try await worker.setup.transport.nextHeartbeat()
  #expect(again.request.object == refused.request.object)
  worker.monotonic.advance(by: .milliseconds(30))
  again.answer(try worker.reply(to: try #require(try again.body(HeartbeatBody.self).clock), behind: 0))
  try await value(of: round)
  let next = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(
    next.clock.lastExchange
      == HeartbeatExchange(sentAtMilliseconds: sentAt, receivedAtMilliseconds: sentAt + 50))
}

/// A step too small for the guard to see, here 3 s ahead between two heartbeats, shows as an exchange that shares
/// no offset with the estimate: the estimate starts again from it alone, counted as `reset`.
@Test(.timeLimit(.minutes(1))) func anExchangeThatSharesNoOffsetWithTheEstimateStartsItAgain() async throws {
  let worker = try MeasuringWorker()
  try await worker.round { clock in try worker.reply(to: clock) }
  worker.setup.fleet.clock.advance(by: 3)
  try await worker.round { clock in try worker.reply(to: clock, behind: 5_000) }
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == -5.0075)
}

/// An exchange 15 s after the estimate's whose bounds are no further from its bounds than the floor, 5 ms, and the
/// drift since, 500 ppm of 15 s, is the same offset drifting; 1 ms further, it is a step. Both are settings.
@Test(
  .timeLimit(.minutes(1)),
  arguments: zip([2_049, 2_050, 3_000] as [Int64], [WorkerLimits.standard, WorkerLimits.standard, nil]))
func anExchangeWithinTheToleranceIsTheSameOffset(behind: Int64, limits: WorkerLimits?) async throws {
  let wide = try WorkerLimits(clockOffsetRestartFloorMilliseconds: 1_000, clockOffsetRestartDriftPpm: 100)
  let worker = try MeasuringWorker(limits: limits ?? wide)
  try await worker.round { clock in try worker.reply(to: clock) }
  worker.pass(seconds: 15)
  try await worker.round { clock in try worker.reply(to: clock, behind: behind) }
  let restarted = behind == 2_050
  #expect(
    worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"]) == (restarted ? 1 : nil))
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == (restarted ? 1 : 2))
}

/// After 8 h without an exchange, the narrow samples from before are widened by the drift those hours allow, so the
/// first exchange after it is the estimate at once, whether the offset crept 40 ms meanwhile or stepped 3 s. Only the
/// step starts the estimate again: the drift a restart allows stops at the window's span of heartbeats.
@Test(.timeLimit(.minutes(1)), arguments: [2_040, 5_000] as [Int64])
func aWorkersEstimateGrownStaleGivesWayToTheNextExchangeAtOnce(behind: Int64) async throws {
  let worker = try MeasuringWorker()
  try await worker.round(wait: .milliseconds(20)) { clock in try worker.reply(to: clock) }
  worker.pass(seconds: 15)
  try await worker.round(wait: .milliseconds(20)) { clock in try worker.reply(to: clock) }
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == -1.9975)
  worker.pass(seconds: 28_800)
  try await worker.round { clock in try worker.reply(to: clock, behind: behind) }
  // Bounds behind - 11 and behind + 26, within 18.5 ms and 39 µs of drift since it was signed.
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == -Double(2 * behind + 15) / 2_000)
  let bound = try #require(worker.metrics.value(MetricCatalogue.clockOffsetBoundSeconds))
  #expect(abs(bound - 0.018539) < 1e-9)
  let reset = worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"])
  #expect(reset == (behind == 5_000 ? 1 : nil))
}

/// The tolerance's floor is from 1 to 1000 ms and its drift from 100 to 1000 ppm.
@Test(.timeLimit(.minutes(1))) func theWorkersRestartToleranceIsSetWithinItsRanges() throws {
  #expect(WorkerLimits.clockOffsetRestartFloorRange == 1...1_000)
  #expect(WorkerLimits.standard.clockOffsetRestartFloorMilliseconds == 5)
  #expect(WorkerLimits.clockOffsetRestartDriftRange == 100...1_000)
  #expect(WorkerLimits.standard.clockOffsetRestartDriftPpm == 500)
  for value in [0, 1_001] as [Int64] {
    #expect(
      throws: WorkerLimitError(
        name: "clock_offset_restart_floor_milliseconds", value: value, allowed: 1...1_000)
    ) { try WorkerLimits(clockOffsetRestartFloorMilliseconds: value) }
  }
  for value in [99, 1_001] as [Int64] {
    #expect(
      throws: WorkerLimitError(name: "clock_offset_restart_drift_ppm", value: value, allowed: 100...1_000)
    ) { try WorkerLimits(clockOffsetRestartDriftPpm: value) }
  }
}

/// A step the clock guard sees starts the worker's estimate again: forward, or a fall of 2 s or more from `ok` or
/// `holding` into a worse state. Its gauges go and it is counted as `reset`, but the next heartbeat still echoes the
/// last exchange, whose answered time is its sent time plus the monotonic clock's span, so the coordinator's
/// estimate is not dropped.
@Test(.timeLimit(.minutes(1)), arguments: [10, -10, -3] as [TimeInterval])
func aStepTheGuardSeesStartsTheWorkersEstimateAgain(step: TimeInterval) async throws {
  let worker = try MeasuringWorker()
  let first = try await worker.round { clock in try worker.reply(to: clock) }
  let sentAt = try #require(first.clock.sentAtMilliseconds)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) != nil)
  worker.setup.fleet.clock.advance(by: step)
  await worker.engine.watch()
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == nil)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetBoundSeconds) == nil)
  #expect(worker.metrics.value(MetricCatalogue.clockRoundTripSeconds) == nil)
  // Time passes before the next heartbeat is signed.
  worker.monotonic.advance(by: .seconds(1))
  let next = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(
    next.clock.lastExchange
      == HeartbeatExchange(sentAtMilliseconds: sentAt, receivedAtMilliseconds: sentAt + 40))
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 2)
}

/// An answer to a heartbeat signed before a step the guard saw, which arrives after it, is stale: it would bring back
/// a sample of the clock before the step, and its echo. It is counted apart from an answer no offset fits.
@Test(.timeLimit(.minutes(1))) func anAnswerToAHeartbeatSignedBeforeAStepIsStale() async throws {
  let worker = try MeasuringWorker()
  let first = try await worker.round { clock in try worker.reply(to: clock) }
  let sentAt = try #require(first.clock.sentAtMilliseconds)
  worker.pass(seconds: 15)
  let engine = worker.engine
  let round = Task { try await engine.heartbeat() }
  let inFlight = try await worker.setup.transport.nextHeartbeat()
  let clock = try #require(try inFlight.body(HeartbeatBody.self).clock)
  worker.setup.fleet.clock.advance(by: 10)
  await engine.watch()
  worker.monotonic.advance(by: .milliseconds(40))
  inFlight.answer(try worker.reply(to: clock))
  try await value(of: round)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "stale"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "discarded"]) == nil)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) == nil)
  let next = try await worker.round { clock in try worker.reply(to: clock) }
  #expect(
    next.clock.lastExchange
      == HeartbeatExchange(sentAtMilliseconds: sentAt, receivedAtMilliseconds: sentAt + 40))
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "taken"]) == 2)
}

/// A step back under a second that only crosses a whole second, which the guard's whole seconds show as `holding`
/// by 1 s, is no fall, and neither is a clock coming back from `behind` to `holding`: neither starts the estimate
/// again.
@Test(.timeLimit(.minutes(1))) func neitherASubSecondStepBackNorARecoveryStartsTheEstimateAgain() async throws
{
  let worker = try MeasuringWorker()
  try await worker.round { clock in try worker.reply(to: clock) }
  // At 0.25 s into its second: 0.5 s back is the second before the mark.
  worker.setup.fleet.clock.advance(by: -0.5)
  await worker.engine.watch()
  #expect(await worker.engine.environment.clockGuard.status.state == .holding)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"]) == nil)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) != nil)
  worker.setup.fleet.clock.advance(by: -9.5)
  await worker.engine.watch()
  #expect(await worker.engine.environment.clockGuard.status.state == .behind)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"]) == 1)
  worker.monotonic.advance(by: .seconds(1))
  try await worker.round { clock in try worker.reply(to: clock) }
  worker.setup.fleet.clock.advance(by: 7)
  await worker.engine.watch()
  #expect(await worker.engine.environment.clockGuard.status.state == .holding)
  #expect(worker.metrics.value(MetricCatalogue.clockSamplesTotal, ["result": "reset"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetSeconds) != nil)
}

/// The estimate is the narrowest of as many exchanges as the window, a setting from 1 to 32.
@Test(.timeLimit(.minutes(1))) func theWorkersEstimateIsTheNarrowestOfItsWindow() async throws {
  #expect(WorkerLimits.clockOffsetWindowRange == 1...32)
  #expect(WorkerLimits.standard.clockOffsetWindow == 8)
  for value in [0, 33] as [Int64] {
    #expect(
      throws: WorkerLimitError(name: "clock_offset_window", value: value, allowed: 1...32)
    ) { try WorkerLimits(clockOffsetWindow: value) }
  }
  let worker = try MeasuringWorker(limits: try WorkerLimits(clockOffsetWindow: 1))
  try await worker.round(wait: .milliseconds(20)) { clock in try worker.reply(to: clock) }
  try await worker.round(wait: .milliseconds(80)) { clock in try worker.reply(to: clock) }
  let bound = try #require(worker.metrics.value(MetricCatalogue.clockOffsetBoundSeconds))
  #expect(abs(bound - 0.038579) < 1e-9)
}

// MARK: Limits

/// The worker's own limit on its clock's offset from the coordinator's, which its start gate is judged by: from 1000
/// to 60000 ms, and over what a step can go unseen by in its estimate, the restart tolerance over the window's span
/// of heartbeats, so the estimate cannot show within the limit a clock that stepped past it.
@Test(.timeLimit(.minutes(1))) func theWorkersRefuseLimitIsWithinItsRangeAndOverTheRestartTolerance() throws {
  #expect(WorkerLimits.clockOffsetRefuseRange == 1_000...60_000)
  #expect(WorkerLimits.standard.clockOffsetRefuseMilliseconds == 5_000)
  for value in [999, 60_001] as [Int64] {
    #expect(
      throws: WorkerLimitError(
        name: "clock_offset_refuse_milliseconds", value: value, allowed: 1_000...60_000)
    ) { try WorkerLimits(clockOffsetRefuseMilliseconds: value) }
  }
  // 1 000 ms, plus 1 000 ppm of 32 heartbeats' 480 s: a step of up to 1 480 ms can go unseen.
  func widest(refuse: Int64) throws -> WorkerLimits {
    try WorkerLimits(
      clockOffsetWindow: 32, clockOffsetRestartFloorMilliseconds: 1_000, clockOffsetRestartDriftPpm: 1_000,
      clockOffsetRefuseMilliseconds: refuse)
  }
  #expect(
    throws: WorkerLimitError(name: "clock_offset_refuse_milliseconds", value: 1_480, allowed: 1_481...60_000)
  ) { try widest(refuse: 1_480) }
  #expect(try widest(refuse: 1_481).clockOffsetRefuseMilliseconds == 1_481)
}

/// After a start the worker claims nothing until its own estimate is certainly within its refuse limit, its bound
/// included (docs/spec/time.md, "Limits"), and logs `clock_unmeasured` once. An answer without the coordinator's
/// times measures nothing; one beyond the limit, or reaching past it, keeps the gate shut. Once open it stays open
/// until the worker starts again. This worker's clock is ahead of the coordinator's on purpose.
@Test(.timeLimit(.minutes(1))) func aWorkerClaimsNothingUntilItsClockIsCertainlyWithinItsRefuseLimit()
  async throws
{
  let worker = try MeasuringWorker()
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetMeasured) == 0)
  try await worker.round { _ in
    .heartbeat(try worker.setup.reply(rosters: try worker.setup.chain(), clock: .some(nil)))
  }
  #expect(try await worker.engine.claim() == .notClaiming)
  #expect(try await worker.engine.claim() == .notClaiming)
  #expect(worker.setup.log.entries("clock_unmeasured").map { $0.metadata["refuse_milliseconds"] } == ["5000"])
  // 6 s ahead, then within 5 s by its offset but not by its bound: [4 980, 5 015] ms.
  for behind: Int64 in [6_000, 4_990] {
    try await worker.round { clock in try worker.reply(to: clock, behind: behind) }
    #expect(try await worker.engine.claim() == .notClaiming)
  }
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetMeasured) == 0)
  try await worker.round { clock in try worker.reply(to: clock, behind: 4_000) }
  #expect(try await worker.claimSent() == .noOffer)
  #expect(worker.metrics.value(MetricCatalogue.clockOffsetMeasured) == 1)
  try await worker.round { clock in try worker.reply(to: clock, behind: 6_000) }
  #expect(try await worker.claimSent() == .noOffer)
  #expect(worker.setup.log.entries("clock_unmeasured").count == 1)
}

/// A start shuts the gate again: the worker measures afresh, from its first answer.
@Test(.timeLimit(.minutes(1))) func aRestartedWorkerClaimsNothingUntilItMeasuresItsClockAgain() async throws {
  let setup = try EngineSetup()
  _ = try await setup.readyEngine()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(clock: .some(nil)))
  #expect(try await engine.claim() == .notClaiming)
  #expect(setup.log.entries("clock_unmeasured").count == 1)
  try await setup.heartbeatRound(engine, reply: try setup.reply())
  let claiming = Task { try await engine.claim() }
  try await setup.transport.next { if case .claim = $0 { true } else { false } }.answer(.noOffer)
  #expect(try await value(of: claiming) == .noOffer)
}

/// The worker logs each move of its clock standing the coordinator reports, raises `clock_offset_warning` or
/// `clock_offset_refused` for a move into either, and exports it; an answer without one leaves it. It refuses
/// nothing on the coordinator's word: by its own estimate, 2 s, it claims. The coordinator here reports the node
/// beyond its limits on purpose.
@Test(.timeLimit(.minutes(1))) func aWorkerReportsTheStandingTheCoordinatorGivesItAndRefusesNothingOnIt()
  async throws
{
  let worker = try MeasuringWorker()
  func reported(_ standing: ClockStanding) -> ReportedClockStanding {
    ReportedClockStanding(
      standing: standing, offsetMilliseconds: 6_000, boundMilliseconds: 18, warnMilliseconds: 1_000,
      refuseMilliseconds: 5_000)
  }
  for standing: ClockStanding in [.ok, .refused, .refused, .warning] {
    try await worker.round { clock in try worker.reply(to: clock, standing: reported(standing)) }
  }
  try await worker.round { clock in try worker.reply(to: clock) }
  #expect(
    worker.setup.alerts.all == [
      .clockOffsetRefused(reported(.refused)), .clockOffsetWarning(reported(.warning)),
    ])
  let moves = worker.setup.log.entries("clock_standing_changed")
  #expect(
    moves.map { "\($0.metadata["from"] ?? "")-\($0.metadata["to"] ?? "")" } == [
      "none-ok", "ok-refused", "refused-warning",
    ])
  #expect(moves.last?.metadata["offset_milliseconds"] == "6000")
  #expect(moves.last?.metadata["bound_milliseconds"] == "18")
  #expect(moves.last?.metadata["refuse_milliseconds"] == "5000")
  #expect(worker.metrics.value(MetricCatalogue.clockStanding, ["standing": "warning"]) == 1)
  #expect(worker.metrics.value(MetricCatalogue.clockStanding, ["standing": "refused"]) == 0)
  #expect(try await worker.claimSent() == .noOffer)
}

/// A coordinator that reports the node `unmeasured`, as it does after it starts, completes its reading from the
/// next heartbeat's echo: the worker sends that heartbeat at once, at most once a round, and only after an answer
/// with the coordinator's times, which the echo carries back.
@Test(.timeLimit(.minutes(1))) func aWorkerTheCoordinatorHasNotMeasuredHeartbeatsAgainAtOnce() async throws {
  let worker = try MeasuringWorker()
  let unmeasured = ReportedClockStanding(
    standing: .unmeasured, offsetMilliseconds: nil, boundMilliseconds: nil, warnMilliseconds: 1_000,
    refuseMilliseconds: 5_000)
  let engine = worker.engine
  let round = Task { try await engine.heartbeat() }
  let first = try await worker.setup.transport.nextHeartbeat()
  let firstClock = try #require(try first.body(HeartbeatBody.self).clock)
  worker.monotonic.advance(by: .milliseconds(40))
  first.answer(try worker.reply(to: firstClock, standing: unmeasured))
  let second = try await worker.setup.transport.nextHeartbeat()
  let secondClock = try #require(try second.body(HeartbeatBody.self).clock)
  #expect(secondClock.lastExchange?.sentAtMilliseconds == firstClock.sentAtMilliseconds)
  second.answer(try worker.reply(to: secondClock, standing: unmeasured))
  try await value(of: round)
  #expect(worker.setup.transport.sent == 2)
  try await worker.round { _ in
    .heartbeat(
      try worker.setup.reply(rosters: try worker.setup.chain(), clock: .some(nil), clockStanding: unmeasured))
  }
  #expect(worker.setup.transport.sent == 3)
  #expect(!worker.setup.transport.hasPending)
}

/// The worker feeds its clock guard its estimate against its refuse limit, bound included, at each answer and each
/// watch: `agrees` certainly within, `disputes` certainly beyond, `unsure` neither, with none, after a step the
/// guard saw, or once the estimate has aged past the limit. The guard adopts a forward step only while it agrees,
/// and keeps the monotonic clock's pace while it disputes. This worker's clock is ahead on purpose.
@Test(.timeLimit(.minutes(1))) func aWorkerFeedsItsClockGuardItsEstimateAgainstItsRefuseLimit() async throws {
  let worker = try MeasuringWorker()
  let clockGuard = await worker.engine.environment.clockGuard
  #expect(clockGuard.agreement == .unsure)
  for (behind, agreement): (Int64, ClockAgreement) in [
    (2_000, .agrees), (6_000, .disputes), (4_990, .unsure),
  ] {
    try await worker.round { clock in try worker.reply(to: clock, behind: behind) }
    #expect(clockGuard.agreement == agreement)
  }
  // [4 890, 4 925] ms: within, until 150 s of drift at 500 ppm reach past 5 s.
  try await worker.round { clock in try worker.reply(to: clock, behind: 4_900) }
  #expect(clockGuard.agreement == .agrees)
  worker.pass(seconds: 140)
  await worker.engine.watch()
  #expect(clockGuard.agreement == .agrees)
  worker.pass(seconds: 20)
  await worker.engine.watch()
  #expect(clockGuard.agreement == .unsure)
  try await worker.round { clock in try worker.reply(to: clock) }
  #expect(clockGuard.agreement == .agrees)
  worker.setup.fleet.clock.advance(by: 10)
  await worker.engine.watch()
  #expect(clockGuard.agreement == .unsure)
}
