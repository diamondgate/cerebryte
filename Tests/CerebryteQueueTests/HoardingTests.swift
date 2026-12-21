import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Offer hoarding: limits on what one node can hold without doing the work (docs/spec/job-queue.md, "Limits on
// what a node holds").

private func tuned(_ change: (inout QueuePolicy.Tuning) -> Void) throws -> QueuePolicy {
  var tuning = QueuePolicy.Tuning()
  change(&tuning)
  return try QueuePolicy(tuning)
}

private func waitingClaim(_ harness: Harness, by node: String) -> Task<ClaimOutcome, any Error> {
  let claim = Result { try harness.fleet.claim(by: node, waitSeconds: 25) }
  return Task { try await harness.queue.claim(try claim.get()) }
}

@Test(.timeLimit(.minutes(1))) func aNewerClaimReplacesTheNodesWaitingOne() async throws {
  let harness = try Harness()
  try await harness.heartbeat(Fleet.mac)
  try await harness.heartbeat(Fleet.otherMac)
  let other = waitingClaim(harness, by: Fleet.otherMac)
  try await eventually { await harness.queue.waitingClaims == 1 }
  let older = waitingClaim(harness, by: Fleet.mac)
  try await eventually { await harness.queue.waitingClaims == 2 }
  let newer = waitingClaim(harness, by: Fleet.mac)
  #expect(try await value(of: older) == .noWork)
  try await eventually { await harness.queue.waitingClaims == 2 }
  // Two jobs: one each for the newer claim and the other node's.
  _ = try await harness.submit()
  _ = try await harness.submit()
  guard case .offer = try await value(of: newer), case .offer = try await value(of: other) else {
    Issue.record("both remaining claims should get work")
    return
  }
}

@Test(.timeLimit(.minutes(1))) func waitingClaimsPerNodeIsTunable() async throws {
  let harness = try Harness(policy: try tuned { $0.waitingClaimsPerNode = 2 })
  try await harness.heartbeat(Fleet.mac)
  let first = waitingClaim(harness, by: Fleet.mac)
  let second = waitingClaim(harness, by: Fleet.mac)
  try await eventually { await harness.queue.waitingClaims == 2 }
  first.cancel()
  second.cancel()
}

@Test(.timeLimit(.minutes(1))) func aNodeHoldsNoMoreThanItsUnstartedOfferLimit() async throws {
  let harness = try Harness()
  var small = Fleet.defaultSchedule
  small.resources.memoryBytes = 1 << 20
  for _ in 0..<5 { _ = try await harness.submit(schedule: small) }
  try await harness.heartbeat()
  var offers: [Offer] = []
  for _ in 0..<4 { offers.append(try #require(try await harness.claim())) }
  #expect(try await harness.claim() == nil)
  try await harness.start(offers[0])
  #expect(try await harness.claim() != nil)
}

@Test(.timeLimit(.minutes(1))) func aNodeThatLetsAJobsOffersLapseIsExcludedFromIt() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  for attempt in 1...3 {
    let offer = try await harness.offer(to: Fleet.mac)
    #expect(offer.attempt == Int64(attempt))
    try await harness.heartbeat(Fleet.mac)
    try await harness.sweep(after: 61)
  }
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) == nil)
  #expect(try await harness.offer(to: Fleet.otherMac).jobID == job.jobID)
}

/// `node` refuses `offer` because its clock refuses new work.
private func refuseForTheClock(_ offer: Offer, by node: String = Fleet.mac, _ harness: Harness) async throws
  -> JobRecord
{
  try await harness.queue.report(
    try harness.fleet.result(
      offer.jobID, attempt: offer.attempt, outcome: .refused, by: node, reason: ResultBody.clockRefusedReason),
    jobID: offer.jobID, attempt: offer.attempt)
}

/// The node's series of `family`.
private func counted(_ family: MetricFamily, _ harness: Harness) -> Double? {
  harness.queue.metrics.series(family)[["node": Fleet.mac]]
}

/// A node whose clock refuses new work answers an offer `refused`, `clock_refused`: the job is offered again at once,
/// with no retry counted, and every such refusal is counted for the node. An honest worker sends one per episode of
/// its clock refusing work, so a job only it takes still runs on it after one or two; at the third the node is
/// excluded from the job, as one bouncing it would be, and `clock_refusals_repeated` is raised.
@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3] as [Int64])
func aNodeIsExcludedFromAJobOnlyAtTheClockRefusalThreshold(refusals: Int64) async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  for attempt in 1...refusals {
    let offer = try await harness.offer(to: Fleet.mac)
    #expect(offer.jobID == job.jobID)
    #expect(offer.attempt == attempt)
    let refused = try await refuseForTheClock(offer, harness)
    #expect(refused.state == .queued)
    #expect(refused.stateReason == .clockRefused)
    #expect(refused.attempts.last?.endReason == .clockRefused)
  }
  #expect(counted(MetricCatalogue.nodeClockRefusalsTotal, harness) == Double(refusals))
  #expect(try await harness.job(job.jobID).infrastructureRetries == 0)
  if refusals < JobQueue.defaultClockRefusalsExclusionThreshold {
    let offer = try await harness.offer(to: Fleet.mac)
    #expect(try await harness.start(offer).state == .running)
    #expect(harness.alerts.all.isEmpty)
    #expect(counted(MetricCatalogue.nodeExclusionsTotal, harness) == nil)
  } else {
    try await harness.heartbeat(Fleet.mac)
    #expect(try await harness.claim(Fleet.mac) == nil)
    #expect(
      harness.alerts.all == [.clockRefusalsRepeated(node: Fleet.mac, jobID: job.jobID, refusals: refusals)])
    #expect(counted(MetricCatalogue.nodeExclusionsTotal, harness) == 1)
    #expect(try await harness.offer(to: Fleet.otherMac).jobID == job.jobID)
  }
}

/// Lapsed offers and clock refusals each count toward their own threshold: two of each exclude the node from
/// nothing.
@Test(.timeLimit(.minutes(1))) func lapsesAndClockRefusalsCountApart() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  for _ in 1...2 {
    _ = try await harness.offer(to: Fleet.mac)
    try await harness.sweep(after: 61)
  }
  for _ in 1...2 { _ = try await refuseForTheClock(try await harness.offer(to: Fleet.mac), harness) }
  #expect(try await harness.offer(to: Fleet.mac).jobID == job.jobID)
}

/// The clock refusal threshold is a coordinator setting.
@Test(.timeLimit(.minutes(1))) func theClockRefusalThresholdIsSet() async throws {
  let harness = try Harness(clockRefusalsExclusionThreshold: 2)
  let job = try await harness.submit()
  for _ in 1...2 { _ = try await refuseForTheClock(try await harness.offer(to: Fleet.mac), harness) }
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) == nil)
  #expect(harness.alerts.all == [.clockRefusalsRepeated(node: Fleet.mac, jobID: job.jobID, refusals: 2)])
}

/// A clock refusal of a side-effects offer lost with its node resolves the job, as a late refusal, without excluding
/// the node from it.
@Test(.timeLimit(.minutes(1))) func aLateRefusalForTheNodesClockDoesNotExcludeItFromTheJob() async throws {
  let harness = try Harness()
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = .sideEffects
  let job = try await harness.submit(schedule: schedule)
  let offer = try await harness.offer(to: Fleet.mac)
  try await harness.sweep(after: 181)
  #expect(try await harness.job(job.jobID).state == .outcomeUnknown)
  let refused = try await refuseForTheClock(offer, harness)
  #expect(refused.state == .queued)
  #expect(refused.stateReason == .lateRefusal)
  #expect(try await harness.offer(to: Fleet.mac).jobID == job.jobID)
}

@Test(.timeLimit(.minutes(1))) func theExclusionThresholdIsTunable() async throws {
  let harness = try Harness(policy: try tuned { $0.abandonedOffersBeforeExclusion = 1 })
  _ = try await harness.submit()
  _ = try await harness.offer(to: Fleet.mac)
  try await harness.sweep(after: 61)
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) == nil)
}
