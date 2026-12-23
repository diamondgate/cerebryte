import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Each heartbeat's reading moves its node's clock standing, and a standing that withholds work holds back what the
// node is offered and may start (docs/spec/time.md, "Limits"). These drive the queue's measure directly, as the API
// does after each heartbeat, so its guards are seen apart from the move that carries a standing out.

private let start = Fleet.start * 1_000
private let standardLimits = ClockOffsetLimitSettings.defaults.limits(vaultNode: false)

/// A heartbeat signed `ahead` milliseconds past the coordinator's clock, by the time it says it was signed at,
/// echoing nothing, and received now: a one-way reading.
@discardableResult
private func oneWay(
  _ harness: Harness, ahead: Int64, node: String = Fleet.mac, limits: ClockOffsetLimits = standardLimits
) -> ClockStandingChange? {
  let now = Int64(harness.fleet.clock.now().timeIntervalSince1970 * 1_000)
  return harness.queue.clockOffsets.exchanged(
    by: node,
    reporting: HeartbeatClock(state: .ok, highWater: Fleet.start, sentAtMilliseconds: now + ahead),
    receivedAt: now, repliedAt: now, at: .milliseconds(now - start), limits: limits)
}

/// Three heartbeats 6 s ahead: `refused`, the move carried out only when `carried`.
private func refuse(_ harness: Harness, carried: Bool) async {
  for _ in 1...3 {
    if let moved = oneWay(harness, ahead: 6_000), carried { await harness.queue.clockStandingChanged(moved) }
  }
}

/// A node heard since the queue started stands `unmeasured`, and is offered work only once an exchange measures
/// its clock; one not heard since, as after a restart, is offered nothing until it is heard and measured again.
@Test(.timeLimit(.minutes(1))) func aNodeIsOfferedWorkOnlyOnceMeasuredSinceTheQueueStarted() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat())
  #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == .unmeasured)
  let unmeasured = try await harness.queue.claim(try harness.fleet.claim(by: Fleet.mac, waitSeconds: 0))
  #expect(unmeasured == .noWork)
  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == .ok)
  let restarted = JobQueue(
    database: harness.database, roster: harness.roster, clock: harness.fleet.clock, sleeper: harness.sleeper,
    metrics: .forTests())
  let unheard = try await restarted.claim(try harness.fleet.claim(by: Fleet.mac, waitSeconds: 0))
  #expect(unheard == .noWork)
  _ = try await restarted.heartbeat(try harness.fleet.heartbeat(by: Fleet.mac))
  let heard = try await restarted.claim(try harness.fleet.claim(by: Fleet.mac, waitSeconds: 0))
  #expect(heard == .noWork)
  await restarted.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  let measured = try await restarted.claim(try harness.fleet.claim(by: Fleet.mac, waitSeconds: 0))
  guard case .offer = measured else {
    Issue.record("no offer once measured: \(measured)")
    return
  }
}

/// While a node is `refused`, a start of an offer it still holds is refused 403 with the coordinator's reading, and
/// the offer ends `clock_offset`, requeued with no retry counted; a claim is refused the same way, and counted.
@Test(.timeLimit(.minutes(1))) func aRefusedNodesStartAndClaimAreRefusedWithTheReading() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  await refuse(harness, carried: false)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == .refused)
  let figures = try #require(harness.queue.clockOffsets.figures(of: Fleet.mac))
  #expect(figures.boundMilliseconds == nil)
  #expect(figures.offsetMilliseconds >= 5_000)
  #expect(figures.refuseMilliseconds == 5_000)
  await expectRejection(.clockOffsetExceeded(figures)) {
    _ = try await harness.queue.start(
      try harness.fleet.start(offer.jobID, attempt: offer.attempt), jobID: offer.jobID, attempt: offer.attempt
    )
  }
  let requeued = try await harness.job(job.jobID)
  #expect(requeued.state == .queued)
  #expect(requeued.stateReason == .clockOffset)
  #expect(requeued.infrastructureRetries == 0)
  #expect(requeued.attempts.first?.endReason == .clockOffset)
  await expectRejection(.clockOffsetExceeded(figures)) {
    _ = try await harness.queue.claim(try harness.fleet.claim(by: Fleet.mac, waitSeconds: 0))
  }
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeClockOffsetWithheldTotal, ["node": Fleet.mac]) == 2)
}

/// While a node is `refused`, a heartbeat that lists an offer it holds is taken, and the offer `withdrawn`, ended
/// `clock_offset`; the attempt it runs goes on.
@Test(.timeLimit(.minutes(1))) func aRefusedNodesListedOfferIsWithdrawnAndItsRunningAttemptGoesOn()
  async throws
{
  let harness = try Harness()
  let running = try await harness.submit()
  let first = try await harness.offer()
  _ = try await harness.start(first)
  _ = try await harness.submit()
  let held = try #require(try await harness.claim())
  await refuse(harness, carried: false)
  let replies = try await harness.heartbeat(
    running: [
      AttemptReference(jobID: first.jobID, attempt: first.attempt),
      AttemptReference(jobID: held.jobID, attempt: held.attempt),
    ])
  #expect(replies.map(\.status) == [.started, .withdrawn])
  #expect(try await harness.job(running.jobID).state == .running)
  #expect(try await harness.job(held.jobID).attempts.first?.endReason == .clockOffset)
}

/// The move into `refused` ends every offer the node holds `clock_offset` and its waiting claims with no work, and is
/// raised and logged; the move back out lets it claim again. No end for its clock excludes it from a job.
@Test(.timeLimit(.minutes(1))) func theMoveIntoRefusedEndsOffersAndWaitingClaimsAndNeverExcludes()
  async throws
{
  var settings = ClockOffsetLimitSettings()
  settings.samples = 1
  let limits = settings.limits(vaultNode: false)
  var tuning = QueuePolicy.Tuning()
  tuning.abandonedOffersBeforeExclusion = 2
  let harness = try Harness(policy: try QueuePolicy(tuning), clockOffsetLimits: settings)
  let job = try await harness.submit()
  for round in 1...3 {
    let offer = try await harness.offer()
    #expect(offer.jobID == job.jobID)
    #expect(offer.attempt == Int64(round))
    let waiting = Task {
      try await harness.queue.claim(try harness.fleet.claim(by: Fleet.mac, waitSeconds: 25))
    }
    try await eventually { await harness.queue.waitingClaims == 1 }
    let moved = try #require(oneWay(harness, ahead: 6_000, limits: limits))
    await harness.queue.clockStandingChanged(moved)
    #expect(try await waiting.value == .noWork)
    let ended = try await harness.job(job.jobID)
    #expect(ended.state == .queued)
    #expect(ended.attempts.last?.endReason == .clockOffset)
    await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
    #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == .ok)
    harness.fleet.clock.advance(by: 1)
  }
  #expect(try await harness.job(job.jobID).infrastructureRetries == 0)
  #expect(
    harness.alerts.everything.filter { if case .clockOffsetRefused = $0 { true } else { false } }.count == 3)
  // The first exchange's move out of `unmeasured`, then three into `refused` and three back.
  #expect(
    harness.notices.all.filter { if case .clockStandingChanged = $0 { true } else { false } }.count == 7)
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeClockOffsetWithheldTotal, ["node": Fleet.mac]) == 6)
  #expect(harness.queue.metrics.value(MetricCatalogue.nodeExclusionsTotal, ["node": Fleet.mac]) == nil)
}

/// A lapsed `side_effects` offer is held until its node's next heartbeat signed after the claim, as the node may have
/// run it (docs/spec/job-queue.md, "Offers that lapse"): the move into `refused` leaves it held, and that heartbeat,
/// not listing it, requeues it as lapsed.
@Test(.timeLimit(.minutes(1))) func theMoveIntoRefusedLeavesALapsedSideEffectsOfferHeld() async throws {
  var settings = ClockOffsetLimitSettings()
  settings.samples = 1
  let harness = try Harness(clockOffsetLimits: settings)
  var sideEffects = Fleet.defaultSchedule
  sideEffects.retrySafety = .sideEffects
  let job = try await harness.submit(schedule: sideEffects)
  _ = try await harness.offer()
  try await harness.sweep(after: 61)
  let moved = try #require(oneWay(harness, ahead: 6_000, limits: settings.limits(vaultNode: false)))
  #expect(moved.to == .refused)
  await harness.queue.clockStandingChanged(moved)
  let held = try await harness.job(job.jobID)
  #expect(held.state == .assigned)
  #expect(held.attempts.map(\.state) == [.offered])

  #expect(try await harness.heartbeat().isEmpty)
  let requeued = try await harness.job(job.jobID)
  #expect(requeued.state == .queued)
  #expect(requeued.stateReason == .offerTimedOut)
  #expect(requeued.attempts.map(\.endReason) == [.offerTimedOut])
}

/// An offer ended `clock_offset` is no lapse in the exclusion count either: a node whose one lapse excludes it from
/// a job is counted excluded at that lapse, whatever ended for its clock before it.
@Test(.timeLimit(.minutes(1))) func anOfferEndedForTheClockLeavesTheExclusionToTheLapseThatMakesIt()
  async throws
{
  var settings = ClockOffsetLimitSettings()
  settings.samples = 1
  let limits = settings.limits(vaultNode: false)
  var tuning = QueuePolicy.Tuning()
  tuning.abandonedOffersBeforeExclusion = 1
  let harness = try Harness(policy: try QueuePolicy(tuning), clockOffsetLimits: settings)
  let job = try await harness.submit()
  _ = try await harness.offer()
  await harness.queue.clockStandingChanged(try #require(oneWay(harness, ahead: 6_000, limits: limits)))
  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  #expect(try await harness.job(job.jobID).attempts.last?.endReason == .clockOffset)
  #expect(harness.queue.metrics.value(MetricCatalogue.nodeExclusionsTotal, ["node": Fleet.mac]) == nil)

  #expect(try await harness.offer().attempt == 2)
  harness.clock.advance(by: 61)
  try await harness.heartbeat()
  try await harness.queue.sweep()
  #expect(try await harness.job(job.jobID).attempts.last?.endReason == .offerTimedOut)
  #expect(harness.queue.metrics.value(MetricCatalogue.nodeExclusionsTotal, ["node": Fleet.mac]) == 1)
}

/// A vault node is judged by the lesser of the vault's limits and the fleet's, never looser.
@Test(.timeLimit(.minutes(1))) func aVaultNodeIsJudgedByTheTighterLimits() throws {
  var settings = ClockOffsetLimitSettings()
  settings.vaultRefuseMilliseconds = 9_000
  settings.vaultWarnMilliseconds = 500
  let harness = try Harness(clockOffsetLimits: settings)
  let roster = try #require(harness.roster.current?.roster)
  #expect(
    harness.queue.clockOffsetLimits(for: Fleet.vault, under: roster)
      == ClockOffsetLimits(warnMilliseconds: 500, refuseMilliseconds: 5_000, samples: 3))
  #expect(
    harness.queue.clockOffsetLimits(for: Fleet.mac, under: roster)
      == ClockOffsetLimits(warnMilliseconds: 1_000, refuseMilliseconds: 5_000, samples: 3))
  let standard = try Harness().queue
  #expect(
    standard.clockOffsetLimits(for: Fleet.vault, under: roster)
      == ClockOffsetLimits(warnMilliseconds: 1_000, refuseMilliseconds: 2_000, samples: 3))
}

/// The limits are taken within their ranges, and the refuse limit never below the warn limit.
@Test(.timeLimit(.minutes(1))) func theQueueTakesItsLimitsWithinTheirRanges() throws {
  var settings = ClockOffsetLimitSettings()
  settings.warnMilliseconds = 10
  settings.refuseMilliseconds = 100_000
  settings.samples = 0
  let clamped = try Harness(clockOffsetLimits: settings).queue.clockOffsetLimits
  #expect(clamped.warnMilliseconds == 250)
  #expect(clamped.refuseMilliseconds == 60_000)
  #expect(clamped.samples == 1)
}

/// `serve` refuses a limit outside its range, a refuse limit below its warn limit, and a warn limit a step of a
/// node's clock could hide under: the restart floor plus the drift over the window's span of heartbeats.
@Test(.timeLimit(.minutes(1))) func serveRefusesLimitsOutOfRangeOutOfOrderOrUnderTheRestartTolerance() throws
{
  func invalid(_ change: (inout ClockOffsetLimitSettings) -> Void, window: Int64 = 8, floor: Int64 = 5)
    -> String?
  {
    var settings = ClockOffsetLimitSettings()
    change(&settings)
    do {
      try settings.validate(window: window, restartFloorMilliseconds: floor, restartDriftPPM: 500)
      return nil
    } catch {
      return error.description
    }
  }
  #expect(invalid { _ in } == nil)
  #expect(
    invalid { $0.samples = 21 } == "clock_offset_samples is 21; it must be from 1 to 20")
  #expect(
    invalid { $0.vaultRefuseMilliseconds = 999 }
      == "clock_offset_vault_refuse_milliseconds is 999; it must be from 1000 to 60000")
  #expect(
    invalid {
      $0.warnMilliseconds = 6_000
    }
      == "clock_offset_refuse_milliseconds is 5000; it must be at least clock_offset_warn_milliseconds, 6000")
  // 5 ms and 500 ppm of 8 heartbeats of 15 s: 65 ms, under 250 ms; 200 ms and 500 ppm of 32: 440 ms, not.
  #expect(invalid { $0.warnMilliseconds = 250 } == nil)
  let hidden = try #require(invalid({ $0.vaultWarnMilliseconds = 250 }, window: 32, floor: 200))
  #expect(hidden.hasPrefix("a clock step of up to 440000 microseconds can go unseen"))
  #expect(
    hidden.hasSuffix(
      "it must be under 250 milliseconds, the least of clock_offset_warn_milliseconds and clock_offset_vault_warn_milliseconds"
    ))
}
