import CerebryteProtocol
import Foundation
import Testing

// A body that carries its signer's time in milliseconds is checked against its header's time in whole seconds
// (docs/spec/job-queue.md, "Heartbeat"), so the two floors agree at every reading.

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    1_800_000_000, 1_800_000_000.000_4, 1_800_000_000.5, 1_800_000_000.999_9, 1_800_000_000.999_999_9,
  ])
func wholeMillisecondsAreWithinTheWholeSecond(seconds: TimeInterval) {
  let date = Date(timeIntervalSince1970: seconds)
  let milliseconds = wholeMilliseconds(date)
  #expect(wholeSeconds(milliseconds: milliseconds) == wholeSeconds(date))
  #expect((0...999).contains(milliseconds - wholeSeconds(date) * 1000))
}

@Test(.timeLimit(.minutes(1))) func wholeMillisecondsFloorTheReading() {
  #expect(wholeMilliseconds(Date(timeIntervalSince1970: 1_800_000_000.123_9)) == 1_800_000_000_123)
  #expect(wholeMilliseconds(Date(timeIntervalSince1970: -0.000_5)) == -1)
  #expect(wholeSeconds(milliseconds: -1) == -1)
  #expect(wholeSeconds(milliseconds: -1_000) == -1)
  #expect(wholeSeconds(milliseconds: 1_999) == 1)
}

/// A clock no milliseconds can hold saturates, as whole seconds do, and a NaN clock reads as the earliest time.
@Test(.timeLimit(.minutes(1))) func wholeMillisecondsSaturate() {
  #expect(wholeMilliseconds(Date(timeIntervalSince1970: 1e300)) == .max)
  #expect(wholeMilliseconds(Date(timeIntervalSince1970: -1e300)) == .min)
  #expect(wholeMilliseconds(Date(timeIntervalSince1970: .nan)) == .min)
}
