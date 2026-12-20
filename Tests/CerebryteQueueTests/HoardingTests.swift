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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNewerClaimReplacesTheNodesWaitingOne() async throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func waitingClaimsPerNodeIsTunable() async throws {
  let harness = try Harness(policy: try tuned { $0.waitingClaimsPerNode = 2 })
  try await harness.heartbeat(Fleet.mac)
  let first = waitingClaim(harness, by: Fleet.mac)
  let second = waitingClaim(harness, by: Fleet.mac)
  try await eventually { await harness.queue.waitingClaims == 2 }
  first.cancel()
  second.cancel()
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeHoldsNoMoreThanItsUnstartedOfferLimit() async throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeThatLetsAJobsOffersLapseIsExcludedFromIt() async throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theExclusionThresholdIsTunable() async throws {
  let harness = try Harness(policy: try tuned { $0.abandonedOffersBeforeExclusion = 1 })
  _ = try await harness.submit()
  _ = try await harness.offer(to: Fleet.mac)
  try await harness.sweep(after: 61)
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) == nil)
}
