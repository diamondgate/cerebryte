import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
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
/// node does. Returns the replies to the last heartbeat.
@discardableResult
private func elapse(
  _ seconds: Int64, in harness: Harness, node: String = Fleet.mac, running: [AttemptReference] = []
) async throws -> [AttemptReply] {
  var stops: [AttemptReply] = []
  var left = seconds
  while left > 0 {
    let step = min(left, JobObjects.heartbeatInterval)
    harness.clock.advance(by: TimeInterval(step))
    stops = try await harness.heartbeat(node, running: running)
    try await harness.queue.sweep()
    left -= step
  }
  return stops
}

// MARK: Runtime deadline (docs/spec/job-queue.md, "Runtime deadline")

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

/// What the clock guard says of its refusals, set by hand.
private final class SetRefusals: Sendable {
  private let held = Mutex(ClockRefusals.neverRefused)

  var value: ClockRefusals {
    get { held.withLock { $0 } }
    set { held.withLock { $0 = newValue } }
  }
}

/// A running attempt's `settles_by` is one sweep interval past the bound the sweep reads, the time refused while it
/// ran included: the sweep leaves it at that bound and has settled it by `settles_by`.
@Test(.timeLimit(.minutes(1))) func theSweepSettlesARunningAttemptByItsSettlesBy() async throws {
  let refusals = SetRefusals()
  let harness = try Harness(clockRefusals: { refusals.value })
  let offer = try await harness.running()
  let started = harness.clock.unixSeconds
  harness.clock.advance(by: 10)
  refusals.value = ClockRefusals(refusedSeconds: 7, takingWorkSince: harness.clock.unixSeconds)
  try await elapse(1, in: harness, running: [reference(offer)])
  let settlesBy = try #require(try await harness.job(offer.jobID).attempts.first?.settlesBy)
  #expect(settlesBy == started + 600 + 7 + 300 + 5)
  let interval = harness.queue.policy.sweepInterval
  try await elapse(settlesBy - interval - harness.clock.unixSeconds, in: harness, running: [reference(offer)])
  #expect(try await harness.job(offer.jobID).state == .running)
  try await elapse(interval, in: harness, running: [reference(offer)])
  #expect(harness.clock.unixSeconds == settlesBy)
  #expect(try await harness.job(offer.jobID).stateReason == .runtimeExceeded)
}

/// Only a running attempt has a `settles_by`, computed at each read from the grace and sweep interval then in force.
@Test(.timeLimit(.minutes(1))) func settlesByIsOfARunningAttemptAndMovesWithATuning() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  #expect(try await harness.job(offer.jobID).attempts.map(\.settlesBy) == [nil])
  try await harness.start(offer)
  let started = harness.clock.unixSeconds
  #expect(try await harness.job(offer.jobID).attempts.map(\.settlesBy) == [started + 600 + 300 + 5])
  try await harness.tune {
    $0.runtimeGraceSeconds = 900
    $0.sweepIntervalSeconds = 10
  }
  #expect(try await harness.job(offer.jobID).attempts.map(\.settlesBy) == [started + 600 + 900 + 10])
  try await harness.report(offer, .succeeded)
  #expect(try await harness.job(offer.jobID).attempts.map(\.settlesBy) == [nil])
}

/// Only what lived through a refusal is pushed out for it: an attempt running since before the clock took work
/// again has its runtime deadline pushed out by the time refused; one started since keeps its own.
@Test(.timeLimit(.minutes(1))) func onlyAnAttemptRunningBeforeARefusalEndedIsPushedOutForIt() async throws {
  let refusals = SetRefusals()
  let harness = try Harness(clockRefusals: { refusals.value })
  let before = try await harness.running()
  harness.clock.advance(by: 10)
  let since = try await harness.running()
  refusals.value = ClockRefusals(refusedSeconds: 1_000, takingWorkSince: harness.clock.unixSeconds)
  try await elapse(901, in: harness, running: [reference(before), reference(since)])
  #expect(try await harness.job(before.jobID).state == .running)
  #expect(try await harness.job(since.jobID).stateReason == .runtimeExceeded)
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
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [.started])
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
  #expect(try await elapse(15, in: harness, running: [reference(offer)]).statuses == [.started])
  try await elapse(15, in: harness, node: Fleet.otherMac)
  let newer = try #require(try await harness.claim(Fleet.otherMac))
  #expect(newer.attempt == 2)
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
      == [AttemptReply(jobID: offer.jobID, attempt: 1, status: .stop(.superseded, cancelObject: nil))])
}

@Test(.timeLimit(.minutes(1))) func aCanceledJobThatOverrunsIsCanceledNotRetried() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  _ = try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  try await elapse(901, in: harness, running: [reference(offer)])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .canceled)
  #expect(job.stateReason == .runtimeExceeded)
}

// MARK: Offers that lapse (docs/spec/job-queue.md, "Offers that lapse")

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
  // Held: the node may have run it without acknowledgment, so it is offered to no one else yet.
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

/// A heartbeat signed before the claim that drew a held offer says nothing of that offer: one held in transit past
/// the offer's timeout leaves it held, offered to no one else, and the node's next heartbeat signed since releases it.
@Test(.timeLimit(.minutes(1))) func aDelayedHeartbeatSignedBeforeTheClaimLeavesTheOfferHeld() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: 1)
  let delayed = try harness.fleet.heartbeat()
  harness.clock.advance(by: 1)
  let offer = try #require(try await harness.claim())
  try await harness.sweep(after: 61)
  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.queue.heartbeat(delayed).attempts.isEmpty)
  #expect(try await harness.job(offer.jobID).attempts.map(\.state) == [.offered])
  #expect(try await harness.claim(Fleet.otherMac) == nil)
  #expect(try await harness.heartbeat(Fleet.mac).isEmpty)
  #expect(try await harness.job(offer.jobID).state == .queued)
  #expect(try await harness.claim(Fleet.otherMac)?.attempt == 2)
}

/// A copy of the node's last heartbeat before the claim, its replay record pruned, releases no held offer; nor does
/// a heartbeat signed in the same second as the claim, which may have been signed before it.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aCopiedOrSameSecondHeartbeatLeavesTheOfferHeld(sameSecond: Bool) async throws {
  // Under production trust, which records no development-key acceptance a copy would repeat.
  let harness = try Harness(trust: .production)
  _ = try await harness.submit(schedule: sideEffects)
  let last = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(last)
  await harness.queue.completeClockExchange(of: Fleet.mac, agreeingWith: harness.clock)
  if !sameSecond { harness.clock.advance(by: 1) }
  let unlisted = sameSecond ? try harness.fleet.heartbeat() : last
  let offer = try #require(try await harness.claim())
  try await harness.sweep(after: 61)
  try harness.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  #expect(try await harness.queue.heartbeat(unlisted).attempts.isEmpty)
  #expect(try await harness.job(offer.jobID).attempts.map(\.state) == [.offered])
  #expect(try await harness.heartbeat(Fleet.mac).isEmpty)
  #expect(try await harness.job(offer.jobID).attempts.map(\.state) == [.abandoned])
}

/// A heartbeat signed a second after the claim that drew a held offer, and after all else the coordinator took from
/// the node, releases it.
@Test(.timeLimit(.minutes(1))) func aHeartbeatSignedASecondAfterTheClaimReleasesTheOffer() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  try await harness.heartbeat(Fleet.mac)
  let claimedAt = harness.clock.unixSeconds
  let offer = try #require(try await harness.claim())
  try await harness.sweep(after: 61)
  let after = try harness.fleet.heartbeat(issuedAt: claimedAt + 1)
  #expect(try await harness.queue.heartbeat(after).attempts.isEmpty)
  #expect(try await harness.job(offer.jobID).attempts.map(\.state) == [.abandoned])
}

@Test(.timeLimit(.minutes(1))) func aHeldOfferListedInAHeartbeatIsALateStart() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [.started])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .running)
  #expect(job.stateReason == .startedByHeartbeat)
  #expect(job.attempts.map(\.state) == [.running])
  // Listing it asked to start it: no violation.
  #expect(harness.alerts.all.isEmpty)
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 0)
  // Tracked as normal from here.
  #expect(try await elapse(15, in: harness, running: [reference(offer)]).statuses == [.started])
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
  #expect(harness.alerts.all.isEmpty)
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
    harness.alerts.all == [.startedWithoutAcknowledgment(node: Fleet.mac, jobID: offer.jobID, attempt: 1)])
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

// MARK: Results for attempts never started (docs/spec/job-queue.md, "Offers that lapse")

private func violations(in harness: Harness) throws -> Int64 {
  try harness.scalar("SELECT count(*) FROM node_events WHERE reason = 'started_without_acknowledgment'")
}

@Test(.timeLimit(.minutes(1))) func aResultForAnOfferNeverStartedIsAViolationAndRefused() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .succeeded) }
  let violation = QueueAlert.startedWithoutAcknowledgment(node: Fleet.mac, jobID: offer.jobID, attempt: 1)
  #expect(harness.alerts.all == [violation])
  #expect(try violations(in: harness) == 1)
  // Logged and raised once per attempt.
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .failed) }
  #expect(harness.alerts.all == [violation])
  #expect(try await harness.job(offer.jobID).state == .assigned)
}

@Test(.timeLimit(.minutes(1))) func aResultForAWithdrawnOfferIsAViolationAndStale() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  harness.clock.advance(by: 61)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [.withdrawn])
  #expect(harness.alerts.all.isEmpty)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
  #expect(
    harness.alerts.all == [.startedWithoutAcknowledgment(node: Fleet.mac, jobID: offer.jobID, attempt: 1)])
  #expect(try violations(in: harness) == 1)
}

@Test(.timeLimit(.minutes(1))) func aRefusalOrAStartedAttemptsResultIsNoViolation() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let refusedLate = try await harness.offer()
  try await harness.sweep(after: 61)
  await expectRejection(.staleAttempt) { try await harness.report(refusedLate, .refused) }
  let refused = try await harness.offer()
  try await harness.report(refused, .refused)
  let started = try await harness.running(on: Fleet.otherMac)
  try await harness.report(started, .succeeded, by: Fleet.otherMac)
  #expect(harness.alerts.all.isEmpty)
  #expect(try violations(in: harness) == 0)
}

// MARK: A held offer's cancel and expiry (docs/spec/job-queue.md, "Offers that lapse")

/// A side-effects job whose offer to `Fleet.mac` lapsed while the node stayed alive: held.
private func heldOffer(in harness: Harness, lifetime: Int64 = 3600) async throws -> Offer {
  _ = try await harness.submit(schedule: sideEffects, lifetime: lifetime)
  let offer = try await harness.offer()
  harness.clock.advance(by: 30)
  try await harness.heartbeat(Fleet.mac)
  try await harness.sweep(after: 31)
  #expect(try await harness.job(offer.jobID).attempts.map(\.state) == [.offered])
  return offer
}

/// A held offer whose spec (120 s) has expired since; the node has been silent 91 s, so it is suspect.
private func heldOfferPastItsExpiry(in harness: Harness) async throws -> Offer {
  let offer = try await heldOffer(in: harness, lifetime: 120)
  try await harness.sweep(after: 60)
  #expect(try await harness.job(offer.jobID).state == .assigned)
  return offer
}

@discardableResult
private func cancel(_ offer: Offer, in harness: Harness) async throws -> (Data, JobRecord) {
  let cancel = try harness.fleet.cancel(offer.jobID)
  return (cancel, try await harness.queue.cancel(cancel, jobID: offer.jobID))
}

@Test(.timeLimit(.minutes(1))) func aCancelWhileAnOfferIsHeldWaitsForItsNodesNextHeartbeat() async throws {
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  let (_, requested) = try await cancel(offer, in: harness)
  #expect(requested.state == .cancelRequested)
  #expect(requested.attempts.map(\.state) == [.offered])
  // Not listed: it never ran, so the cancel applies.
  #expect(try await harness.heartbeat(Fleet.mac).isEmpty)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .canceled)
  #expect(job.stateReason == .canceledBySubmitter)
  #expect(job.attempts.map(\.state) == [.canceled])
}

@Test(.timeLimit(.minutes(1))) func aCancelWhileTheNodeIsSuspectIsHeldEvenIfTheOfferStands() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 3600
  let harness = try Harness(policy: try QueuePolicy(tuning))
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  #expect(try await cancel(offer, in: harness).1.state == .cancelRequested)
  #expect(try await harness.heartbeat(Fleet.mac).isEmpty)
  #expect(try await harness.job(offer.jobID).state == .canceled)
}

@Test(.timeLimit(.minutes(1))) func aCancelOnALiveOfferWhoseNodeIsAliveCancelsAtOnce() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  let (_, job) = try await cancel(offer, in: harness)
  #expect(job.state == .canceled)
  #expect(job.attempts.map(\.state) == [.canceled])
}

@Test(.timeLimit(.minutes(1))) func aHeldOffersExpiryWaitsForItsNodesNextHeartbeat() async throws {
  let harness = try Harness()
  let offer = try await heldOfferPastItsExpiry(in: harness)
  #expect(try await harness.heartbeat(Fleet.mac).isEmpty)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .expired)
  #expect(job.attempts.map(\.state) == [.abandoned])
}

@Test(.timeLimit(.minutes(1))) func anUnlistedHeldOfferWithACancelAndAnExpiryPendingIsCanceled() async throws
{
  let harness = try Harness()
  let offer = try await heldOffer(in: harness, lifetime: 120)
  try await cancel(offer, in: harness)
  try await harness.sweep(after: 60)
  #expect(try await harness.job(offer.jobID).state == .cancelRequested)
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.job(offer.jobID).state == .canceled)
}

@Test(.timeLimit(.minutes(1))) func aHeldOfferListedWithACancelPendingIsStoppedAndRunsToItsDeadline()
  async throws
{
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  let (cancelObject, _) = try await cancel(offer, in: harness)
  let stop = AttemptStatus.stop(.canceled, cancelObject: cancelObject)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [stop])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .cancelRequested)
  #expect(job.attempts.map(\.state) == [.running])
  #expect(job.attempts.first?.startedAt == harness.clock.unixSeconds)
  #expect(try await elapse(900, in: harness, running: [reference(offer)]).statuses == [stop])
  try await elapse(1, in: harness, running: [reference(offer)])
  let overdue = try await harness.job(offer.jobID)
  #expect(overdue.state == .outcomeUnknown)
  #expect(overdue.stateReason == .runtimeExceeded)
}

@Test(.timeLimit(.minutes(1))) func aResultForAStoppedHeldOfferIsAViolation() async throws {
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  try await cancel(offer, in: harness)
  try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
  // Told to stop, never to start: whatever it reports, it ran it anyway.
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
  #expect(
    harness.alerts.all == [.startedWithoutAcknowledgment(node: Fleet.mac, jobID: offer.jobID, attempt: 1)])
}

@Test(.timeLimit(.minutes(1))) func aHeldOfferListedAfterItsSpecExpiredIsStoppedAsExpired() async throws {
  let harness = try Harness()
  let offer = try await heldOfferPastItsExpiry(in: harness)
  let stop = AttemptStatus.stop(.jobExpired, cancelObject: nil)
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [stop])
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .cancelRequested)
  #expect(job.stateReason == .specExpired)
  #expect(job.attempts.map(\.state) == [.running])
  #expect(try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [stop])
}

@Test(.timeLimit(.minutes(1))) func aListedHeldOfferWithACancelAndAnExpiryPendingIsStoppedAsCanceled()
  async throws
{
  let harness = try Harness()
  let offer = try await heldOffer(in: harness, lifetime: 120)
  let (cancelObject, _) = try await cancel(offer, in: harness)
  try await harness.sweep(after: 60)
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [
      .stop(.canceled, cancelObject: cancelObject)
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aRefusalAnsweringAStopSaysItNeverRanAndEndsTheJob(canceled: Bool) async throws {
  let harness = try Harness()
  let offer: Offer
  if canceled {
    offer = try await heldOffer(in: harness)
    try await cancel(offer, in: harness)
  } else {
    offer = try await heldOfferPastItsExpiry(in: harness)
  }
  try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
  let job = try await harness.report(offer, .refused)
  #expect(job.state == (canceled ? .canceled : .expired))
  #expect(job.attempts.map(\.state) == [.refused])
  #expect(harness.alerts.all.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aStartOnAHeldOfferWithACancelPendingIsStaleAndCancelsTheJob() async throws
{
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  try await cancel(offer, in: harness)
  await expectRejection(.staleAttempt) { try await harness.start(offer) }
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .canceled)
  #expect(job.attempts.map(\.state) == [.canceled])
}

@Test(.timeLimit(.minutes(1))) func aRefusalOfAHeldOfferWithACancelPendingCancelsTheJob() async throws {
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  try await cancel(offer, in: harness)
  let job = try await harness.report(offer, .refused)
  #expect(job.state == .canceled)
  #expect(job.attempts.map(\.state) == [.refused])
}

@Test(.timeLimit(.minutes(1))) func aStartOnAHeldOfferWhoseSpecExpiredExpiresTheJob() async throws {
  let harness = try Harness()
  let offer = try await heldOfferPastItsExpiry(in: harness)
  await expectRejection(.jobExpired) { try await harness.start(offer) }
  #expect(try await harness.job(offer.jobID).state == .expired)
}

@Test(.timeLimit(.minutes(1))) func aHeldOfferWithACancelPendingWhoseNodeIsLostIsOutcomeUnknown() async throws
{
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  try await cancel(offer, in: harness)
  try await harness.sweep(after: 150)
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .outcomeUnknown)
  #expect(job.stateReason == .nodeLost)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aStandingOfferHeldWhileItsNodeIsSuspectWaitsOutItsExpiry(listed: Bool) async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 3600
  let harness = try Harness(policy: try QueuePolicy(tuning))
  _ = try await harness.submit(schedule: sideEffects, lifetime: 120)
  let offer = try await harness.offer()
  try await harness.sweep(after: 121)
  #expect(try await harness.job(offer.jobID).state == .assigned)
  let replies = try await harness.heartbeat(Fleet.mac, running: listed ? [reference(offer)] : [])
  let job = try await harness.job(offer.jobID)
  if listed {
    #expect(replies.statuses == [.stop(.jobExpired, cancelObject: nil)])
    #expect(job.state == .cancelRequested)
  } else {
    #expect(job.state == .expired)
  }
}

// MARK: Requests for a held offer already told to stop

/// A held offer listed with a cancel (`true`) or the spec's expiry (`false`) pending: told to stop, never to
/// start.
private func stoppedHeldOffer(in harness: Harness, canceled: Bool) async throws -> Offer {
  let offer: Offer
  if canceled {
    offer = try await heldOffer(in: harness)
    try await cancel(offer, in: harness)
  } else {
    offer = try await heldOfferPastItsExpiry(in: harness)
  }
  let replies = try await harness.heartbeat(Fleet.mac, running: [reference(offer)])
  guard case .stop = replies.first?.status else {
    Issue.record("expected a stop, got \(replies)")
    return offer
  }
  return offer
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aStartForAStoppedHeldOfferIsStaleAndEndsTheJob(canceled: Bool) async throws {
  let harness = try Harness()
  let offer = try await stoppedHeldOffer(in: harness, canceled: canceled)
  // A start in flight, or late: it was never told `started`, so it must not be now.
  await expectRejection(.staleAttempt) { try await harness.start(offer) }
  let job = try await harness.job(offer.jobID)
  #expect(job.state == (canceled ? .canceled : .expired))
  #expect(job.attempts.map(\.state) == [canceled ? .canceled : .abandoned])
  #expect(harness.alerts.all.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aRepeatedStartOfARunningAttemptIsStillAcknowledged() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: sideEffects)
  let offer = try await harness.offer()
  let start = try harness.fleet.start(offer.jobID, attempt: offer.attempt)
  #expect(try await harness.queue.start(start, jobID: offer.jobID, attempt: 1).state == .running)
  #expect(try await harness.queue.start(start, jobID: offer.jobID, attempt: 1).state == .running)
  _ = try await harness.queue.cancel(try harness.fleet.cancel(offer.jobID), jobID: offer.jobID)
  #expect(try await harness.queue.start(start, jobID: offer.jobID, attempt: 1).state == .cancelRequested)
}

@Test(.timeLimit(.minutes(1))) func aCancelAfterAnExpiryStopIsKeptAndWins() async throws {
  let harness = try Harness()
  let offer = try await stoppedHeldOffer(in: harness, canceled: false)
  let (cancelObject, requested) = try await cancel(offer, in: harness)
  #expect(requested.state == .cancelRequested)
  #expect(requested.stateReason == .cancelRequested)
  // The next heartbeat carries the cancel, and the node's refusal ends the job as canceled.
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [
      .stop(.canceled, cancelObject: cancelObject)
    ])
  #expect(try await harness.report(offer, .refused).state == .canceled)
}

@Test(.timeLimit(.minutes(1))) func aCancelBeforeTheExpiryStopIsTheOneSent() async throws {
  let harness = try Harness()
  let offer = try await heldOffer(in: harness, lifetime: 120)
  let (cancelObject, _) = try await cancel(offer, in: harness)
  try await harness.sweep(after: 60)
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [
      .stop(.canceled, cancelObject: cancelObject)
    ])
  // A newer cancel replaces it, and is the one sent from then on.
  let (newer, again) = try await cancel(offer, in: harness)
  #expect(again.state == .cancelRequested)
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [reference(offer)]).statuses == [
      .stop(.canceled, cancelObject: newer)
    ])
  #expect(try await harness.report(offer, .refused).state == .canceled)
}

// MARK: Late refusals (docs/spec/job-queue.md, "Offers that lapse")

@Test(.timeLimit(.minutes(1))) func aLateRefusalOfAHeldOfferLostWithItsNodeRequeuesTheJobElsewhere()
  async throws
{
  let harness = try Harness()
  let offer = try await heldOffer(in: harness)
  try await harness.sweep(after: 150)
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
  await expectRejection(.notOwn) { try await harness.report(offer, .refused, by: Fleet.otherMac) }
  let refusal = try harness.fleet.result(offer.jobID, attempt: 1, outcome: .refused)
  let job = try await harness.queue.report(refusal, jobID: offer.jobID, attempt: 1)
  #expect(job.state == .queued)
  #expect(job.stateReason == .lateRefusal)
  #expect(job.infrastructureRetries == 0)
  #expect(job.attempts.map(\.state) == [.lost])
  #expect(job.resultObject == refusal)
  #expect(harness.alerts.all.isEmpty)
  // Taken once; and the node that refused it is never offered it again.
  #expect(try await harness.queue.report(refusal, jobID: offer.jobID, attempt: 1).state == .queued)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) == nil)
  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.claim(Fleet.otherMac)?.attempt == 2)
}

@Test(.timeLimit(.minutes(1))) func aLateRefusalWithACancelPendingCancelsTheJob() async throws {
  let harness = try Harness()
  let offer = try await heldOffer(in: harness, lifetime: 120)
  try await cancel(offer, in: harness)
  try await harness.sweep(after: 150)
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
  let job = try await harness.report(offer, .refused)
  #expect(job.state == .canceled)
  #expect(job.stateReason == .lateRefusal)
}

@Test(.timeLimit(.minutes(1))) func aLateRefusalAfterTheSpecExpiredExpiresTheJob() async throws {
  let harness = try Harness()
  let offer = try await heldOfferPastItsExpiry(in: harness)
  try await harness.sweep(after: 90)
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
  let job = try await harness.report(offer, .refused)
  #expect(job.state == .expired)
  #expect(job.stateReason == .lateRefusal)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aLateRefusalOfAStoppedAttemptPastItsDeadlineEndsTheJob(canceled: Bool) async throws {
  let harness = try Harness()
  let offer = try await stoppedHeldOffer(in: harness, canceled: canceled)
  try await elapse(901, in: harness, running: [reference(offer)])
  let overdue = try await harness.job(offer.jobID)
  #expect(overdue.state == .outcomeUnknown)
  #expect(overdue.stateReason == .runtimeExceeded)
  let job = try await harness.report(offer, .refused)
  #expect(job.state == (canceled ? .canceled : .expired))
  #expect(job.stateReason == .lateRefusal)
  #expect(harness.alerts.all.isEmpty)
}

/// A worker's `refused` for `offer`, with `reason`: by default the one a worker gives for an attempt it was told to
/// start and never began, once the spec has expired.
@discardableResult
private func refuse(
  _ offer: Offer, in harness: Harness, reason: String? = ResultBody.jobExpiredReason
) async throws -> JobRecord {
  try await harness.queue.report(
    try harness.fleet.result(offer.jobID, attempt: offer.attempt, outcome: .refused, reason: reason),
    jobID: offer.jobID, attempt: offer.attempt)
}

/// A side-effects job started on its node, then lost with it once `seconds` have passed: `outcome_unknown`.
private func lostAfterItStarted(
  in harness: Harness, lifetime: Int64, after seconds: TimeInterval, canceled: Bool = false
) async throws -> Offer {
  _ = try await harness.submit(schedule: sideEffects, lifetime: lifetime)
  let offer = try await harness.offer()
  try await harness.start(offer)
  if canceled { try await cancel(offer, in: harness) }
  try await harness.sweep(after: seconds)
  #expect(try await harness.job(offer.jobID).state == .outcomeUnknown)
  return offer
}

/// A job with `safety` started on its node, still running there `seconds` later.
private func runningAfterItStarted(
  in harness: Harness, safety: RetrySafety, lifetime: Int64, after seconds: Int64
) async throws -> Offer {
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = safety
  _ = try await harness.submit(schedule: schedule, lifetime: lifetime)
  let offer = try await harness.offer()
  try await harness.start(offer)
  try await elapse(seconds, in: harness, running: [reference(offer)])
  #expect(try await harness.job(offer.jobID).state == .running)
  return offer
}

/// A node told to start an attempt may have run it, so its word that it never did is taken only once the spec has
/// expired by the coordinator's clock, when no worker begins it any more. Here the spec expires as the refusal
/// arrives: not yet past it.
@Test(.timeLimit(.minutes(1))) func aLateRefusalFromANodeToldToStartIsNotAllowedBeforeTheSpecExpires()
  async throws
{
  let harness = try Harness()
  let offer = try await lostAfterItStarted(in: harness, lifetime: 181, after: 181)
  await expectRejection(.outcomeNotAllowed) { try await refuse(offer, in: harness) }
  let job = try await harness.job(offer.jobID)
  #expect(job.state == .outcomeUnknown, "\(job.state) \(job.stateReason)")
}

/// The path of a recovered attempt: a node told to start a side-effects job, lost before it ran it, refuses it
/// once the spec has expired, as its worker does rather than begin it. The job ends `expired`, or `canceled` with a
/// cancel pending, as a late refusal: never queued again on the word of a node told to start it, even a second
/// past the expiry.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aLateRefusalFromANodeToldToStartEndsTheJobOnceTheSpecHasExpired(canceled: Bool) async throws {
  let harness = try Harness()
  let offer = try await lostAfterItStarted(in: harness, lifetime: 180, after: 181, canceled: canceled)
  let job = try await refuse(offer, in: harness)
  #expect(job.state == (canceled ? .canceled : .expired))
  #expect(job.stateReason == .lateRefusal)
  #expect(job.attempts.map(\.state) == [.lost])
  let stored = try SignedObject(parsing: try #require(job.resultObject))
  #expect(try StrictJSONBody.decode(ResultBody.self, from: stored.body).reason == ResultBody.jobExpiredReason)
  #expect(harness.alerts.all.isEmpty)
}

/// A node told to start an attempt it never began, still running at the coordinator, refuses it once the spec has
/// expired: the job ends `expired`, refused by its worker, whatever its retry safety.
@Test(.timeLimit(.minutes(1)), arguments: [RetrySafety.sideEffects, .idempotent])
func aRefusalFromANodeToldToStartExpiresItsRunningJobOnceTheSpecHasExpired(safety: RetrySafety) async throws {
  let harness = try Harness()
  let offer = try await runningAfterItStarted(in: harness, safety: safety, lifetime: 120, after: 121)
  let job = try await refuse(offer, in: harness)
  #expect(job.state == .expired)
  #expect(job.stateReason == .refusedByWorker)
  #expect(job.attempts.map(\.state) == [.refused])
  #expect(job.attempts.map(\.endReason) == [.refusedByWorker])
  #expect(harness.alerts.all.isEmpty)
}

/// The same refusal with the submitter's cancel pending ends the job `canceled`: the cancel wins, as it does when
/// the refusal arrives after the node was lost, and a job that never ran is not left `outcome_unknown`.
@Test(.timeLimit(.minutes(1)), arguments: [RetrySafety.sideEffects, .idempotent])
func aRefusalFromANodeToldToStartCancelsItsCancelRequestedJobOnceTheSpecHasExpired(safety: RetrySafety)
  async throws
{
  let harness = try Harness()
  let offer = try await runningAfterItStarted(in: harness, safety: safety, lifetime: 120, after: 121)
  try await cancel(offer, in: harness)
  #expect(try await harness.job(offer.jobID).state == .cancelRequested)
  let job = try await refuse(offer, in: harness)
  #expect(job.state == .canceled)
  #expect(job.stateReason == .canceledBySubmitter)
  #expect(job.attempts.map(\.state) == [.refused])
  #expect(job.attempts.map(\.endReason) == [.refusedByWorker])
  #expect(harness.alerts.all.isEmpty)
}

/// Past the spec's expiry, a node told to start an attempt is taken at its word that it never ran it only when it
/// says why: the spec expired. Any other refusal from it stays `outcome_not_allowed`, lost or running.
@Test(
  .timeLimit(.minutes(1)), arguments: [nil, ResultBody.clockRefusedReason, "submitter_not_active"],
  [false, true])
func aRefusalFromANodeToldToStartIsTakenOnlyForTheSpecsExpiry(reason: String?, lost: Bool) async throws {
  let harness = try Harness()
  let offer =
    lost
    ? try await lostAfterItStarted(in: harness, lifetime: 120, after: 181)
    : try await runningAfterItStarted(in: harness, safety: .sideEffects, lifetime: 120, after: 121)
  let before = try await harness.job(offer.jobID)
  await expectRejection(.outcomeNotAllowed) { try await refuse(offer, in: harness, reason: reason) }
  #expect(try await harness.job(offer.jobID).state == before.state)
}
