import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage
@testable import CerebryteWorker

// A request whose body carries the time it was signed at is signed at one reading of the raw clock, the same one
// the body is made from (docs/spec/job-queue.md, "Heartbeat"), so the two agree however the clock moves.

/// A raw clock that moves on a second every time it is read: a second reading would be seen.
private final class MovingClock: WallClock {
  private let clock: ManualClock

  init(_ clock: ManualClock) { self.clock = clock }

  func now() -> Date {
    defer { clock.advance(by: 1) }
    return clock.now()
  }
}

private struct NoBootClock: BootClock {
  func now() -> BootReading? { nil }
}

@Test(.timeLimit(.minutes(1))) func aRequestIsIssuedAtTheReadingItsBodyIsMadeFrom() throws {
  let fleet = try Fleet()
  fleet.clock.advance(by: 0.999_9)
  let database = try inMemoryWorkerDatabase()
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: database), system: MovingClock(fleet.clock),
    monotonic: ManualSleepClock(),
    boot: NoBootClock(), markWriteInterval: ClockGuard.workerMarkWriteInterval)
  let signer = RequestSigner(identity: fleet.nodeIdentity(), fleetID: Fleet.fleetID, signingBy: clockGuard)
  let reading = clockGuard.rawReading()
  let request = try signer.sign(
    .heartbeat, at: reading.instant,
    body: HeartbeatBody(
      capacity: Fleet.defaultCapacity, running: [],
      clock: HeartbeatClock(state: .ok, highWater: Fleet.start, sentAtMilliseconds: reading.milliseconds)),
    under: nil)
  let header = try SignedObject(parsing: request.encoded).header
  #expect(header.issuedAt == wholeSeconds(milliseconds: reading.milliseconds))
  #expect(header.expiresAt == header.issuedAt + RequestSigner.lifetime(of: .heartbeat))
}
