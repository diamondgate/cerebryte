import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aJobRunsToSuccess() async throws {
  let harness = try Harness()
  let submitted = try await harness.submit()
  #expect(submitted.state == .queued)
  #expect(submitted.submitter == Fleet.laptop)
  #expect(submitted.band == .batch)
  #expect(submitted.reasons == [.submittedUnderDevelopmentKey])

  let offer = try await harness.offer()
  #expect(offer.jobID == submitted.jobID)
  #expect(offer.attempt == 1)
  #expect(offer.offerExpiresAt == harness.clock.unixSeconds + 60)
  #expect(try await harness.job(offer.jobID).state == .assigned)
  // The offer carries the exact signed bytes, for the worker to verify.
  #expect(
    try SignedObject(parsing: offer.jobSpec).contentHash.map { String(format: "%02x", $0) }.joined()
      == offer.jobID)

  let started = try await harness.start(offer)
  #expect(started.state == .running)
  #expect(started.attempts.first?.state == .running)

  let finished = try await harness.report(offer, .succeeded)
  #expect(finished.state == .succeeded)
  #expect(finished.attempts.first?.state == .succeeded)
  #expect(finished.resultObject != nil)
  #expect(finished.reasons == [.submittedUnderDevelopmentKey, .offered, .started, .succeeded])
  #expect(finished.history.map(\.toState) == [.queued, .assigned, .running, .succeeded])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aProductionRosterAcceptsWithoutTheDevelopmentMark() async throws {
  let harness = try Harness(trust: .production)
  #expect(try await harness.submit().reasons == [.submitted])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aJobThatFailsIsNotRetried() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let failed = try await harness.report(offer, .failed)
  #expect(failed.state == .failed)
  #expect(failed.stateReason == .jobFailed)
  #expect(try await harness.claim() == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cancellingAQueuedJobIsImmediate() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let cancelled = try await harness.queue.cancel(try harness.fleet.cancel(job.jobID), jobID: job.jobID)
  #expect(cancelled.state == .cancelled)
  #expect(cancelled.stateReason == .cancelledBySubmitter)
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cancellingAnOfferedJobWithdrawsTheOffer() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let cancelled = try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  #expect(cancelled.state == .cancelled)
  #expect(cancelled.attempts.first?.state == .cancelled)
  await expectRejection(.staleAttempt) { try await harness.start(offer) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cancellingARunningJobGoesThroughItsWorker() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let cancel = try harness.fleet.cancel(offer.jobID)
  let requested = try await harness.queue.cancel(cancel, jobID: offer.jobID)
  #expect(requested.state == .cancelRequested)

  // The worker learns of it from its next heartbeat, with the submitter's signed cancel to verify.
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  #expect(
    replies == [
      AttemptReply(
        jobID: offer.jobID, attempt: offer.attempt, status: .stop(.cancelled, cancelObject: cancel))
    ])

  let cancelled = try await harness.report(offer, .cancelled)
  #expect(cancelled.state == .cancelled)
  #expect(cancelled.stateReason == .cancelledBySubmitter)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cancellingARunningSideEffectsJobLeavesItsOutcomeUnknown() async throws {
  let harness = try Harness()
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = .sideEffects
  let offer = try await harness.running(schedule: schedule)
  _ = try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  #expect(try await harness.report(offer, .cancelled).state == .outcomeUnknown)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aJobThatFinishesDespiteACancelKeepsItsResult() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  _ = try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cancellingAFinishedJobIsRefused() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.report(offer, .succeeded)
  await expectRejection(.alreadyTerminal) {
    try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cancellingTwiceAnswersWithTheCancelledJob() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let cancel = try harness.fleet.cancel(job.jobID)
  _ = try await harness.queue.cancel(cancel, jobID: job.jobID)
  #expect(try await harness.queue.cancel(cancel, jobID: job.jobID).state == .cancelled)
  #expect(
    try await harness.queue.cancel(try harness.fleet.cancel(job.jobID), jobID: job.jobID).state == .cancelled)
}

/// A cancel by the job's submitter, issued `secondsAgo` before now.
private func cancel(_ jobID: String, issuedSecondsAgo secondsAgo: Int64 = 0, in harness: Harness) throws
  -> Data
{
  try harness.fleet.sign(
    .jobCancel, body: harness.fleet.encode(CancelBody(jobID: jobID)), by: Fleet.laptop,
    issuedAt: harness.clock.unixSeconds - secondsAgo, lifetime: 300)
}

/// The cancel the running job's node is told to verify.
private func relayedCancel(of offer: Offer, in harness: Harness) async throws -> Data? {
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  guard case .stop(.cancelled, let cancel) = replies.first?.status else { return nil }
  return cancel
}

/// A cancel that expired before its node heard of it would never stop the job; the submitter's newer one
/// replaces it, and the node is relayed that one.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNewerCancelReplacesTheHeldOne() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let first = try cancel(offer.jobID, in: harness)
  _ = try await harness.queue.cancel(first, jobID: offer.jobID)
  harness.clock.advance(by: 600)
  #expect(try await relayedCancel(of: offer, in: harness) == first)
  let newer = try cancel(offer.jobID, in: harness)
  let replaced = try await harness.queue.cancel(newer, jobID: offer.jobID)
  #expect(replaced.state == .cancelRequested)
  #expect(replaced.reasons.suffix(2) == [.cancelRequested, .cancelRequested])
  #expect(try await relayedCancel(of: offer, in: harness) == newer)
  #expect(try await harness.report(offer, .cancelled).state == .cancelled)
}

/// Only a cancel issued later than the held one replaces it; an older one, or one issued in the same second, is
/// answered with the job and changes nothing. A repeat of a replaced cancel is still answered.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anOlderCancelLeavesTheHeldOne() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let older = try cancel(offer.jobID, issuedSecondsAgo: 20, in: harness)
  let sameSecond = try cancel(offer.jobID, issuedSecondsAgo: 10, in: harness)
  let held = try cancel(offer.jobID, issuedSecondsAgo: 10, in: harness)
  let replaced = try cancel(offer.jobID, issuedSecondsAgo: 30, in: harness)
  _ = try await harness.queue.cancel(replaced, jobID: offer.jobID)
  _ = try await harness.queue.cancel(held, jobID: offer.jobID)
  for cancel in [older, sameSecond, replaced] {
    #expect(try await harness.queue.cancel(cancel, jobID: offer.jobID).state == .cancelRequested)
  }
  #expect(try await relayedCancel(of: offer, in: harness) == held)
  #expect(try await harness.job(offer.jobID).reasons.filter { $0 == .cancelRequested }.count == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anUnstartedJobExpiresWithItsSpec() async throws {
  let harness = try Harness()
  let job = try await harness.submit(lifetime: 600)
  try await harness.sweep(after: 600)
  #expect(try await harness.job(job.jobID).state == .queued)
  try await harness.sweep(after: 1)
  let expired = try await harness.job(job.jobID)
  #expect(expired.state == .expired)
  #expect(expired.stateReason == .specExpired)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anOfferedJobExpiresWithItsSpecAndItsOfferIsAbandoned() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 3600
  let harness = try Harness(policy: try QueuePolicy(tuning))
  _ = try await harness.submit(lifetime: 600)
  let offer = try await harness.offer()
  harness.clock.advance(by: 601)
  await expectRejection(.jobExpired) { try await harness.start(offer) }
  let expired = try await harness.job(offer.jobID)
  #expect(expired.state == .expired)
  #expect(expired.attempts.first?.state == .abandoned)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anUnacknowledgedOfferTimesOutAndTheJobIsOfferedAgain() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let first = try await harness.offer()
  harness.clock.advance(by: 40)
  try await harness.heartbeat()
  try await harness.sweep(after: 21)
  let requeued = try await harness.job(first.jobID)
  #expect(requeued.state == .queued)
  #expect(requeued.stateReason == .offerTimedOut)
  #expect(requeued.infrastructureRetries == 0)
  await expectRejection(.staleAttempt) { try await harness.start(first) }

  let second = try await harness.offer(to: Fleet.otherMac)
  #expect(second.jobID == first.jobID)
  #expect(second.attempt == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func startingAfterTheOfferTimeoutIsRefusedEvenBeforeTheSweep() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  harness.clock.advance(by: 61)
  await expectRejection(.offerExpired) { try await harness.start(offer) }
  #expect(try await harness.job(offer.jobID).state == .queued)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aWorkerRefusalRequeuesTheJobAwayFromThatNode() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let refused = try await harness.report(offer, .refused)
  #expect(refused.state == .queued)
  #expect(refused.stateReason == .refusedByWorker)
  #expect(refused.infrastructureRetries == 0)
  #expect(refused.attempts.first?.state == .refused)

  #expect(try await harness.claim(Fleet.mac) == nil)
  #expect(try await harness.offer(to: Fleet.otherMac).jobID == offer.jobID)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [RetrySafety.idempotent, .checkpointed])
func aLostNodesRetryableJobIsRetriedAfterBackOff(safety: RetrySafety) async throws {
  let harness = try Harness()
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = safety
  let offer = try await harness.running(schedule: schedule)
  try await harness.heartbeat(Fleet.otherMac)
  try await harness.sweep(after: 61)
  #expect(try await harness.job(offer.jobID).state == .running)  // suspect: nothing running is moved
  try await harness.heartbeat(Fleet.otherMac)
  try await harness.sweep(after: 120)

  let lost = try await harness.job(offer.jobID)
  #expect(lost.state == .queued)
  #expect(lost.stateReason == .nodeLost)
  #expect(lost.infrastructureRetries == 1)
  #expect(lost.attempts.first?.state == .lost)
  #expect(lost.notBefore == harness.clock.unixSeconds + 30)

  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.claim(Fleet.otherMac) == nil)  // backing off
  harness.clock.advance(by: 30)
  #expect(try await harness.claim(Fleet.otherMac)?.attempt == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLostNodesSideEffectsJobIsNeverRunAgain() async throws {
  let harness = try Harness()
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = .sideEffects
  let offer = try await harness.running(schedule: schedule)
  try await harness.sweep(after: 181)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .outcomeUnknown)
  #expect(job.stateReason == .nodeLost)
  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.claim(Fleet.otherMac) == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func infrastructureRetriesStopAtTheLimit() async throws {
  let harness = try Harness()
  let first = try await harness.running()
  #expect(try await harness.report(first, .infrastructureFailure).state == .queued)
  harness.clock.advance(by: 30)
  let second = try await harness.offer()
  try await harness.start(second)
  #expect(try await harness.report(second, .infrastructureFailure).infrastructureRetries == 2)
  harness.clock.advance(by: 120)
  let third = try await harness.offer()
  try await harness.start(third)
  let exhausted = try await harness.report(third, .infrastructureFailure)
  #expect(exhausted.state == .failed)
  #expect(exhausted.stateReason == .retriesExhausted)
  #expect(exhausted.attempts.map(\.state) == [.failed, .failed, .failed])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func noRetryIsScheduledPastTheSpecsExpiry() async throws {
  let harness = try Harness()
  _ = try await harness.submit(lifetime: 100)
  let offer = try await harness.offer()
  try await harness.start(offer)
  harness.clock.advance(by: 80)
  let failed = try await harness.report(offer, .infrastructureFailure)
  #expect(failed.state == .failed)
  #expect(failed.stateReason == .expiredBeforeRetry)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSuspectNodeLosesItsOffersButKeepsItsRunningJobs() async throws {
  let harness = try Harness()
  let running = try await harness.running()
  _ = try await harness.submit()
  let offered = try await harness.offer()
  try await harness.sweep(after: 61)
  #expect(try await harness.job(running.jobID).state == .running)
  let requeued = try await harness.job(offered.jobID)
  #expect(requeued.state == .queued)
  #expect(requeued.stateReason == .nodeSuspect)
  await expectRejection(.heartbeatRequired) { try await harness.claim(Fleet.mac) }
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) != nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func silenceIsMeasuredFromCoordinatorStartAfterARestart() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let sleeper = ManualSleepClock()
  var offer: Offer
  do {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: sleeper)
    _ = try await queue.submit(try fleet.jobSpec())
    _ = try await queue.heartbeat(try fleet.heartbeat())
    guard case .offer(let made) = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
    offer = made
    _ = try await queue.start(try fleet.start(made.jobID, attempt: 1), jobID: made.jobID, attempt: 1)
  }
  // The coordinator was down for ten minutes; the node kept running the job.
  fleet.clock.advance(by: 600)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  let restarted = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: sleeper)
  try await restarted.sweep()
  #expect(try await restarted.job(offer.jobID, for: Fleet.laptop).state == .running)
  fleet.clock.advance(by: 30)
  _ = try await restarted.heartbeat(
    try fleet.heartbeat(running: [AttemptReference(jobID: offer.jobID, attempt: 1)]))
  try await restarted.sweep()
  #expect(try await restarted.job(offer.jobID, for: Fleet.laptop).state == .running)
  // Silence from then on counts as usual.
  fleet.clock.advance(by: 181)
  try await restarted.sweep()
  #expect(try await restarted.job(offer.jobID, for: Fleet.laptop).state == .queued)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func heartbeatOmissionsAreNotActedOn() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  #expect(try await harness.heartbeat(running: []) == [])
  #expect(try await harness.job(offer.jobID).state == .running)
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSuspendedSubmittersQueuedJobsAreCancelledAtOfferTime() async throws {
  let harness = try Harness()
  let job = try await harness.submit(by: Fleet.agent)
  let suspended = try harness.fleet.successor(of: harness.fleet.roster) { document in
    if let index = document.identities.firstIndex(where: { $0.id == Fleet.agent }) {
      document.identities[index].status = .suspended
    }
  }
  harness.roster.replace(with: RosterHolder.Trust(roster: suspended, highestEpochSeen: 1))
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  // A suspended identity reads nothing; reinstated, it finds the job cancelled.
  await expectRejection(.permissionDenied(.subjectNotActive)) {
    try await harness.job(job.jobID, for: Fleet.agent)
  }
  let reinstated = try harness.fleet.successor(of: suspended) { document in
    if let index = document.identities.firstIndex(where: { $0.id == Fleet.agent }) {
      document.identities[index].status = .active
    }
  }
  harness.roster.replace(with: RosterHolder.Trust(roster: reinstated, highestEpochSeen: 1))
  let cancelled = try await harness.job(job.jobID, for: Fleet.agent)
  #expect(cancelled.state == .cancelled)
  #expect(cancelled.stateReason == .submitterNotActive)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func readsAreOwnOnlyAndPaged() async throws {
  let harness = try Harness()
  var mine: [String] = []
  for _ in 0..<5 {
    mine.append(try await harness.submit().jobID)
    harness.clock.advance(by: 1)
  }
  let theirs = try await harness.submit(by: Fleet.agent)
  await expectRejection(.notFound) { try await harness.job(theirs.jobID, for: Fleet.laptop) }
  await expectRejection(.notFound) { try await harness.job("not-a-job-id", for: Fleet.laptop) }

  let first = try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: nil)
  #expect(first.jobs.map(\.jobID) == Array(mine.prefix(2)))
  let second = try await harness.queue.jobs(
    for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: first.nextCursor)
  #expect(second.jobs.map(\.jobID) == Array(mine[2..<4]))
  let last = try await harness.queue.jobs(
    for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: second.nextCursor)
  #expect(last.jobs.map(\.jobID) == [mine[4]])
  #expect(last.nextCursor == nil)

  _ = try await harness.queue.cancel(try harness.fleet.cancel(mine[0]), jobID: mine[0])
  let cancelled = try await harness.queue.jobs(
    for: Fleet.laptop, state: .cancelled, band: nil, limit: 10, cursor: nil)
  #expect(cancelled.jobs.map(\.jobID) == [mine[0]])
  #expect(
    try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: .ci, limit: 10, cursor: nil).jobs
      .isEmpty)

  await expectRejection(.invalidQuery("invalid cursor")) {
    try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: "garbage")
  }
  await expectRejection(.invalidQuery("limit must be 1 to 100")) {
    try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 101, cursor: nil)
  }
}
