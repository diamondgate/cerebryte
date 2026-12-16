import CerebryteProtocol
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

/// Moves time on in heartbeat-sized steps, `node` reporting `running` at each step before the sweep, as a live
/// node does. Returns the stop instructions of the last heartbeat.
@discardableResult
private func elapse(
  _ seconds: Int64, in harness: Harness, node: String = Fleet.mac, running: [AttemptReference] = []
) async throws -> [StopInstruction] {
  var stops: [StopInstruction] = []
  var left = seconds
  while left > 0 {
    let step = min(left, QueuePolicy.heartbeatInterval)
    harness.clock.advance(by: TimeInterval(step))
    stops = try await harness.heartbeat(node, running: running)
    try await harness.queue.sweep()
    left -= step
  }
  return stops
}

// MARK: Runtime deadline (N1)

@Test(.timeLimit(.minutes(1))) func anAttemptPastItsRuntimeAndGraceIsAnInfrastructureFailure() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  // max_runtime_seconds 600 plus the 300 s grace: not yet overdue at exactly 900 s.
  try await elapse(900, in: harness, running: [reference(offer)])
  #expect(try await harness.job(offer.jobID).state == .running)
  try await elapse(1, in: harness, running: [reference(offer)])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .queued)
  #expect(job.stateReason == .runtimeExceeded)
  #expect(job.infrastructureRetries == 1)
  #expect(job.notBefore == harness.clock.unixSeconds + 30)
  #expect(job.attempts.map(\.state) == [.lost])
  #expect(job.attempts.map(\.endReason) == [.runtimeExceeded])
}

@Test(.timeLimit(.minutes(1))) func theRuntimeGraceIsTunable() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.runtimeGrace = 60
  let harness = try Harness(policy: try QueuePolicy(tuning))
  let offer = try await harness.running()
  try await elapse(660, in: harness, running: [reference(offer)])
  #expect(try await harness.job(offer.jobID).state == .running)
  try await elapse(1, in: harness, running: [reference(offer)])
  #expect(try await harness.job(offer.jobID).stateReason == .runtimeExceeded)
}

@Test(.timeLimit(.minutes(1))) func anOverdueSideEffectsJobIsOutcomeUnknownUntilItsNodeSaysWhatHappened()
  async throws
{
  let harness = try Harness()
  let offer = try await harness.running(schedule: sideEffects)
  try await elapse(901, in: harness, running: [reference(offer)])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .outcomeUnknown)
  #expect(job.stateReason == .runtimeExceeded)
  // Never run again, and its attempt is never stopped.
  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.claim(Fleet.otherMac) == nil)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).isEmpty)
  // The node may still report what happened.
  let resolved = try await harness.report(offer, .succeeded)
  #expect(resolved.state == .succeeded)
  #expect(resolved.stateReason == .lateResult)
}

@Test(.timeLimit(.minutes(1))) func anOverdueAttemptIsFencedOnlyOnceANewerAttemptExists() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await elapse(901, in: harness, running: [reference(offer)])
  // Requeued, back-off pending, no newer attempt: the node is not told to stop.
  #expect(try await elapse(15, in: harness, running: [reference(offer)]).isEmpty)
  try await elapse(15, in: harness, node: Fleet.otherMac)
  let newer = try #require(try await harness.claim(Fleet.otherMac))
  #expect(newer.attempt == 2)
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
      == [StopInstruction(jobID: offer.jobID, attempt: 1, reason: .superseded, cancelObject: nil)])
}

@Test(.timeLimit(.minutes(1))) func aCancelledJobThatOverrunsIsCancelledNotRetried() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  _ = try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  try await elapse(901, in: harness, running: [reference(offer)])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .cancelled)
  #expect(job.stateReason == .runtimeExceeded)
}

// MARK: Offers that lapse (N2)

@Test(.timeLimit(.minutes(1))) func anIdempotentOfferIsRequeuedAsSoonAsItLapses() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  #expect(try await harness.job(offer.jobID).state == .queued)
}

@Test(.timeLimit(.minutes(1))) func aLapsedSideEffectsOfferWaitsForItsNodesNextHeartbeat() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  try await harness.heartbeat(Fleet.otherMac)
  // Held: the node may have run it without acknowledgement, so it is offered to no one else yet.
  #expect(try await harness.job(offer.jobID).state == .assigned)
  #expect(try await harness.claim(Fleet.otherMac) == nil)
  // The node's next heartbeat does not list it: it never ran, so the job is requeued.
  #expect(try await harness.heartbeat(Fleet.mac).isEmpty)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .queued)
  #expect(job.stateReason == .offerTimedOut)
  #expect(job.attempts.map(\.state) == [.abandoned])
  #expect(try await harness.claim(Fleet.otherMac)?.attempt == 2)
  #expect(harness.alerts.all.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aHeldOfferListedInAHeartbeatWasStartedWithoutAcknowledgement()
  async throws
{
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).isEmpty)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .running)
  #expect(job.stateReason == .startedWithoutAcknowledgement)
  #expect(job.attempts.map(\.state) == [.running])
  let violation = QueueAlert.startedWithoutAcknowledgement(node: Fleet.mac, jobID: offer.jobID, attempt: 1)
  #expect(harness.alerts.all == [violation])
  #expect(
    try harness.scalar(
      "SELECT count(*) FROM node_events WHERE node_id = 'mac-1' AND reason = 'started_without_acknowledgement'"
    )
      == 1)
  // Tracked as normal from here; the violation is recorded once.
  #expect(try await elapse(15, in: harness, running: [reference(offer)]).isEmpty)
  #expect(harness.alerts.all == [violation])
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
}

@Test(.timeLimit(.minutes(1))) func aHeldOffersNodeLostFirstLeavesTheJobOutcomeUnknown() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  try await harness.sweep(after: 60)
  #expect(try await harness.job(offer.jobID).state == .assigned)
  try await harness.sweep(after: 60)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .outcomeUnknown)
  #expect(job.stateReason == .nodeLost)
  #expect(job.attempts.map(\.state) == [.lost])
  // A result for it shows the node ran it unacknowledged; it still resolves the job.
  #expect(try await harness.report(offer, .failed).state == .failed)
  #expect(
    harness.alerts.all == [.startedWithoutAcknowledgement(node: Fleet.mac, jobID: offer.jobID, attempt: 1)])
}

@Test(.timeLimit(.minutes(1))) func aSideEffectsOfferIsHeldWhenItsNodeGoesSuspect() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 3600
  let harness = try Harness(policy: try QueuePolicy(tuning))
  let held = try await harness.submit(schedule: sideEffects)
  let requeued = try await harness.submit()
  _ = try await harness.offer()
  _ = try #require(try await harness.claim())
  try await harness.sweep(after: 61)
  #expect(try await harness.job(held.jobID).state == .assigned)
  #expect(try await harness.job(requeued.jobID).state == .queued)
}

@Test(.timeLimit(.minutes(1)))
func aLapsedIdempotentOfferListedInAHeartbeatIsRequeuedAndRecordedAsAViolation()
  async throws
{
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  harness.clock.advance(by: 61)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).isEmpty)
  #expect(try await harness.job(offer.jobID).state == .queued)
  #expect(
    harness.alerts.all == [.startedWithoutAcknowledgement(node: Fleet.mac, jobID: offer.jobID, attempt: 1)])
}
