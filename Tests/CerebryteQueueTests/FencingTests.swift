import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

private func reference(_ offer: Offer) -> AttemptReference {
  AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
}

private let sideEffects: Schedule = {
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = .sideEffects
  return schedule
}()

// MARK: What is fenced (docs/spec/job-queue.md, "Fencing")

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anotherNodesAttemptIsFencedAndLoggedOnTheNodeNotTheJob() async throws {
  let harness = try Harness()
  let mine = try await harness.running(on: Fleet.mac)
  let theirs = try await harness.running(on: Fleet.otherMac, by: Fleet.agent)
  let unknown = AttemptReference(jobID: String(repeating: "0", count: 64), attempt: 1)
  let replies = try await harness.heartbeat(
    Fleet.mac, running: [reference(mine), reference(theirs), unknown])
  // Every listed attempt is answered, in the order listed.
  #expect(
    replies == [
      AttemptReply(jobID: mine.jobID, attempt: 1, status: .started),
      AttemptReply(jobID: theirs.jobID, attempt: 1, status: .stop(.notAssignedToNode, cancelObject: nil)),
      AttemptReply(jobID: unknown.jobID, attempt: 1, status: .stop(.unknownAttempt, cancelObject: nil)),
    ])
  // Another submitter's history is not the place for this node's claims.
  let other = try await harness.job(theirs.jobID, for: Fleet.agent)
  #expect(other.state == .running)
  #expect(other.reasons == [.submittedUnderDevelopmentKey, .offered, .started])
  #expect(try harness.scalar("SELECT count(*) FROM node_events WHERE node_id = 'mac-1'") == 1)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLostAttemptIsLeftAloneUntilANewerAttemptSupersedesIt() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.sweep(after: 181)
  #expect(try await harness.job(offer.jobID).state == .queued)
  // No newer attempt, the job not terminal: the coordinator does not stop it on its own word.
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [.started])
  harness.clock.advance(by: 30)
  let retry = try await harness.offer(to: Fleet.otherMac)
  #expect(retry.attempt == 2)
  let replies = try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
  #expect(replies.statuses == [.stop(.superseded, cancelObject: nil)])
  #expect(try await harness.job(offer.jobID).history.last?.reason == .fencedSuperseded)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAttemptOfATerminalJobIsFenced() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.report(offer, .succeeded)
  #expect(
    try await harness.heartbeat(running: [reference(offer)]).statuses == [
      .stop(.superseded, cancelObject: nil)
    ])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theAttemptOfAnOutcomeUnknownJobIsNeverStopped() async throws {
  let harness = try Harness()
  let offer = try await harness.running(schedule: sideEffects)
  try await harness.sweep(after: 181)
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
  #expect(try await harness.heartbeat(running: [reference(offer)]).statuses == [.started])
  #expect(try await harness.job(offer.jobID).reasons.last == .nodeLost)
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    (Outcome.succeeded, JobState.succeeded), (.failed, .failed), (.cancelled, .cancelled),
  ])
func aLateResultFromTheAssignedNodeResolvesAnOutcomeUnknownJob(outcome: Outcome, state: JobState)
  async throws
{
  let harness = try Harness()
  let offer = try await harness.running(schedule: sideEffects)
  try await harness.sweep(after: 181)
  try await harness.heartbeat()
  let result = try harness.fleet.result(offer.jobID, attempt: 1, outcome: outcome)
  let job = try await harness.queue.report(result, jobID: offer.jobID, attempt: 1)
  #expect(job.state == state)
  #expect(job.stateReason == .lateResult)
  #expect(job.resultObject == result)
  #expect(job.attempts.last?.state == .lost)
  // Its repeat answers the same; a second, different result is stale.
  #expect(try await harness.queue.report(result, jobID: offer.jobID, attempt: 1).state == state)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLateResultMustBeTheAssignedNodesAndSayWhatHappened() async throws {
  let harness = try Harness()
  let offer = try await harness.running(schedule: sideEffects)
  try await harness.sweep(after: 181)
  await expectRejection(.notOwn) { try await harness.report(offer, .succeeded, by: Fleet.otherMac) }
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .infrastructureFailure) }
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .refused) }
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLateResultIsOnlyForOutcomeUnknownJobs() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.sweep(after: 181)
  #expect(try await harness.job(offer.jobID).state == .queued)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
}

// MARK: A heartbeat listing an offer (docs/spec/job-queue.md, "Offer, then start")

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatListingALiveOfferStartsIt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  #expect(try await harness.heartbeat(running: [reference(offer)]).statuses == [.started])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .running)
  #expect(job.stateReason == .startedByHeartbeat)
  #expect(job.attempts.last?.state == .running)
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatListingALapsedOfferWithdrawsItAndRequeuesTheJob() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  harness.clock.advance(by: 61)
  #expect(try await harness.heartbeat(running: [reference(offer)]).statuses == [.withdrawn])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .queued)
  #expect(job.stateReason == .offerTimedOut)
  #expect(job.attempts.last?.state == .abandoned)
  // Listing it asked to start it; that is no violation, then or when asked again.
  #expect(try await harness.heartbeat(running: [reference(offer)]).statuses == [.withdrawn])
  #expect(harness.alerts.all.isEmpty)
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatListingASupersededOrCancelledOfferWithdrawsIt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let lapsed = try await harness.offer()
  try await harness.sweep(after: 61)
  let newer = try await harness.offer(to: Fleet.otherMac)
  #expect(newer.attempt == 2)
  _ = try await harness.submit()
  let cancelledOffer = try await harness.offer()
  _ = try await harness.queue.cancel(
    try harness.fleet.cancel(cancelledOffer.jobID), jobID: cancelledOffer.jobID)
  let replies = try await harness.heartbeat(running: [reference(lapsed), reference(cancelledOffer)])
  #expect(replies.statuses == [.withdrawn, .withdrawn])
  #expect(
    try harness.scalar("SELECT count(*) FROM job_events WHERE reason = 'fenced_superseded'") == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatListingAnOfferWhoseSpecExpiredExpiresTheJobAndWithdrawsIt()
  async throws
{
  let harness = try Harness()
  _ = try await harness.submit(lifetime: 120)
  let offer = try await harness.offer()
  harness.clock.advance(by: 50)
  try await harness.heartbeat()
  harness.clock.advance(by: 71)
  #expect(try await harness.heartbeat(running: [reference(offer)]).statuses == [.withdrawn])
  #expect(try await harness.job(offer.jobID).state == .expired)
}

// MARK: Bounded work per heartbeat (docs/spec/job-queue.md, "Fencing")

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatsListIsDeduplicatedAndEachFenceLoggedOnce() async throws {
  let harness = try Harness()
  let theirs = try await harness.running(on: Fleet.otherMac, by: Fleet.agent)
  let finished = try await harness.running(on: Fleet.mac)
  try await harness.report(finished, .succeeded)
  let listed =
    Array(repeating: reference(theirs), count: 100) + Array(repeating: reference(finished), count: 100)
  for _ in 0..<3 {
    let replies = try await harness.heartbeat(Fleet.mac, running: listed)
    #expect(
      replies.statuses == [
        .stop(.notAssignedToNode, cancelObject: nil), .stop(.superseded, cancelObject: nil),
      ])
  }
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 1)
  #expect(
    try harness.scalar("SELECT count(*) FROM job_events WHERE reason = 'fenced_superseded'") == 1)
  #expect(try await harness.job(theirs.jobID, for: Fleet.agent).history.count == 3)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatListingTooManyAttemptsIsRefused() async throws {
  let harness = try Harness()
  let listed = (1...Int64(QueuePolicy.maximumListedAttempts + 1)).map {
    AttemptReference(jobID: String(repeating: "0", count: 64), attempt: $0)
  }
  await expectRejection(.invalidBody("running lists at most \(QueuePolicy.maximumListedAttempts) attempts")) {
    try await harness.heartbeat(running: listed)
  }
}
