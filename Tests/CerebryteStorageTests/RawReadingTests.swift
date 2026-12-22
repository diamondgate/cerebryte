import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A span is measured on the monotonic clock from one reading of the raw clock (docs/spec/time.md, "Measurement"),
// so a step of the system clock during it does not move its end.

@Test(.timeLimit(.minutes(1))) func aRawReadingIsRawTimeInWholeMilliseconds() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.system.advance(by: 0.250_6)
  let reading = node.clockGuard.rawReading()
  #expect(reading.milliseconds == Fleet.start * 1_000 + 250)
  #expect(wholeSeconds(reading.instant.date) == Fleet.start)
}

@Test(.timeLimit(.minutes(1))) func aSpansEndIsItsReadingPlusTheMonotonicTimeSince() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  let reading = node.clockGuard.rawReading()
  node.monotonic.advance(by: .milliseconds(1_500))
  node.step(seconds: 30)
  #expect(reading.milliseconds(at: node.clockGuard.elapsed) == Fleet.start * 1_000 + 1_500)
  node.monotonic.advance(by: .microseconds(999))
  node.step(seconds: -60)
  #expect(reading.milliseconds(at: node.clockGuard.elapsed) == Fleet.start * 1_000 + 1_500)
  node.monotonic.advance(by: .microseconds(1))
  #expect(reading.milliseconds(at: node.clockGuard.elapsed) == Fleet.start * 1_000 + 1_501)
}
