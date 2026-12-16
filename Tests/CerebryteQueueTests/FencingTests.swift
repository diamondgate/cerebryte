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

// MARK: What is fenced (decision A)

@Test(.timeLimit(.minutes(1))) func anotherNodesAttemptIsFencedAndLoggedOnTheNodeNotTheJob() async throws {
  let harness = try Harness()
  let mine = try await harness.running(on: Fleet.mac)
  let theirs = try await harness.running(on: Fleet.otherMac, by: Fleet.agent)
  let unknown = AttemptReference(jobID: String(repeating: "0", count: 64), attempt: 1)
  let stops = try await harness.heartbeat(Fleet.mac, running: [reference(mine), reference(theirs), unknown])
  #expect(
    stops == [
      StopInstruction(jobID: theirs.jobID, attempt: 1, reason: .notAssignedToNode, cancelObject: nil),
      StopInstruction(jobID: unknown.jobID, attempt: 1, reason: .unknownAttempt, cancelObject: nil),
    ])
  // Another submitter's history is not the place for this node's claims.
  let other = try await harness.job(theirs.jobID, for: Fleet.agent)
  #expect(other.state == .running)
  #expect(other.reasons == [.submittedUnderDevelopmentKey, .offered, .started])
  #expect(try harness.scalar("SELECT count(*) FROM node_events WHERE node_id = 'mac-1'") == 1)
}

@Test(.timeLimit(.minutes(1))) func aLostAttemptIsLeftAloneUntilANewerAttemptSupersedesIt() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.sweep(after: 181)
  #expect(try await harness.job(offer.jobID).state == .queued)
  // No newer attempt, the job not terminal: the coordinator does not stop it on its own word.
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]) == [])
  harness.clock.advance(by: 30)
  let retry = try await harness.offer(to: Fleet.otherMac)
  #expect(retry.attempt == 2)
  let stops = try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
  #expect(stops.map(\.reason) == [.superseded])
  #expect(try await harness.job(offer.jobID).history.last?.reason == .fencedSuperseded)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
}

@Test(.timeLimit(.minutes(1))) func anAttemptOfATerminalJobIsFenced() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.report(offer, .succeeded)
  #expect(try await harness.heartbeat(running: [reference(offer)]).map(\.reason) == [.superseded])
}

@Test(.timeLimit(.minutes(1))) func theAttemptOfAnOutcomeUnknownJobIsNeverStopped() async throws {
  let harness = try Harness()
  let offer = try await harness.running(schedule: sideEffects)
  try await harness.sweep(after: 181)
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
  #expect(try await harness.heartbeat(running: [reference(offer)]) == [])
  #expect(try await harness.job(offer.jobID).reasons.last == .nodeLost)
}

@Test(
  .timeLimit(.minutes(1)),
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

@Test(.timeLimit(.minutes(1))) func aLateResultMustBeTheAssignedNodesAndSayWhatHappened() async throws {
  let harness = try Harness()
  let offer = try await harness.running(schedule: sideEffects)
  try await harness.sweep(after: 181)
  await expectRejection(.notOwn) { try await harness.report(offer, .succeeded, by: Fleet.otherMac) }
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .infrastructureFailure) }
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .refused) }
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
}

@Test(.timeLimit(.minutes(1))) func aLateResultIsOnlyForOutcomeUnknownJobs() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.sweep(after: 181)
  #expect(try await harness.job(offer.jobID).state == .queued)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
}

// MARK: A heartbeat listing an offer (decision B)

@Test(.timeLimit(.minutes(1))) func aHeartbeatListingALiveOfferStartsIt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  #expect(try await harness.heartbeat(running: [reference(offer)]) == [])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .running)
  #expect(job.stateReason == .startedByHeartbeat)
  #expect(job.attempts.last?.state == .running)
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatListingALapsedOfferRequeuesItWithoutAStop() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  harness.clock.advance(by: 61)
  #expect(try await harness.heartbeat(running: [reference(offer)]) == [])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .queued)
  #expect(job.stateReason == .offerTimedOut)
  #expect(job.attempts.last?.state == .abandoned)
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatListingASupersededOrFinishedOfferFencesIt() async throws {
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
  let stops = try await harness.heartbeat(running: [reference(lapsed), reference(cancelledOffer)])
  #expect(stops.map(\.reason) == [.superseded, .superseded])
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatListingAnOfferWhoseSpecExpiredExpiresTheJobAndFencesIt()
  async throws
{
  let harness = try Harness()
  _ = try await harness.submit(lifetime: 120)
  let offer = try await harness.offer()
  harness.clock.advance(by: 50)
  try await harness.heartbeat()
  harness.clock.advance(by: 71)
  #expect(try await harness.heartbeat(running: [reference(offer)]).map(\.reason) == [.superseded])
  #expect(try await harness.job(offer.jobID).state == .expired)
}

// MARK: Bounded work per heartbeat (review #5)

@Test(.timeLimit(.minutes(1))) func aHeartbeatsListIsDeduplicatedAndEachFenceLoggedOnce() async throws {
  let harness = try Harness()
  let theirs = try await harness.running(on: Fleet.otherMac, by: Fleet.agent)
  let finished = try await harness.running(on: Fleet.mac)
  try await harness.report(finished, .succeeded)
  let listed =
    Array(repeating: reference(theirs), count: 100) + Array(repeating: reference(finished), count: 100)
  for _ in 0..<3 {
    let stops = try await harness.heartbeat(Fleet.mac, running: listed)
    #expect(stops.map(\.reason) == [.notAssignedToNode, .superseded])
  }
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 1)
  #expect(
    try harness.scalar("SELECT count(*) FROM job_events WHERE reason = 'fenced_superseded'") == 1)
  #expect(try await harness.job(theirs.jobID, for: Fleet.agent).history.count == 3)
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatListingTooManyAttemptsIsRefused() async throws {
  let harness = try Harness()
  let listed = (1...Int64(QueuePolicy.maximumListedAttempts + 1)).map {
    AttemptReference(jobID: String(repeating: "0", count: 64), attempt: $0)
  }
  await expectRejection(.invalidBody("running lists at most \(QueuePolicy.maximumListedAttempts) attempts")) {
    try await harness.heartbeat(running: listed)
  }
}
