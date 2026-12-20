import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aWaitingClaimIsWokenByASubmission() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim(waitSeconds: 25)
  let waiting = Task { try await harness.queue.claim(claim) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  let job = try await harness.submit()
  guard case .offer(let offer) = try await value(of: waiting) else { throw HarnessError.noOffer }
  #expect(offer.jobID == job.jobID)
  #expect(await harness.queue.waitingClaims == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aWaitingClaimIsWokenWhenCapacityFrees() async throws {
  let harness = try Harness()
  var large = Fleet.defaultSchedule
  large.resources.memoryBytes = 12 << 30
  let running = try await harness.running(schedule: large)
  _ = try await harness.submit(schedule: large)
  let waiting = Task { try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 25)) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  try await harness.report(running, .succeeded)
  guard case .offer = try await value(of: waiting) else { throw HarnessError.noOffer }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aWaitingClaimEndsEmptyWhenItsWaitRunsOut() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  let waiting = Task { try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 10)) }
  try await eventually { await harness.queue.waitingClaims == 1 && harness.sleeper.sleeperCount == 1 }
  harness.sleeper.advance(by: .seconds(9))
  #expect(await harness.queue.waitingClaims == 1)
  harness.sleeper.advance(by: .seconds(1))
  #expect(try await value(of: waiting) == .noWork)
  #expect(await harness.queue.waitingClaims == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCancelledClaimStopsWaitingAndTakesNoOffer() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  let waiting = Task { try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 25)) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  waiting.cancel()
  #expect(try await value(of: waiting) == .noWork)
  try await eventually { harness.sleeper.sleeperCount == 0 }
  _ = try await harness.submit()
  #expect(try harness.scalar("SELECT count(*) FROM attempts") == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aClaimMayNotWaitLongerThanTheMaximum() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  await expectRejection(.invalidBody("wait_seconds must be 0 to 25")) {
    try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 26))
  }
  await expectRejection(.invalidBody("wait_seconds must be 0 to 25")) {
    try await harness.queue.claim(try harness.fleet.claim(waitSeconds: -1))
  }
}
