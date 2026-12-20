import Testing

@testable import CerebryteWorker

/// Exponential from 1 s to a 30 s cap with full jitter, and never less than a `Retry-After`, which the engine
/// holds to its ceiling.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func backOffDoublesToACapWithFullJitter() {
  var backoff = Backoff()
  let waits = (0..<8).map { _ in backoff.next(retryAfterSeconds: nil, random: { 0.5 }) }
  #expect(
    waits == [
      .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(15),
      .seconds(15),
    ])
  var jittered = Backoff()
  #expect(jittered.next(retryAfterSeconds: nil, random: { 0 }) == .zero)
  var honored = Backoff()
  #expect(honored.next(retryAfterSeconds: 7, random: { 0.5 }) == .seconds(7))
  #expect(honored.next(retryAfterSeconds: 0, random: { 0.5 }) == .seconds(1))

  // After a refusal for a request's time, never less than a minute: the jitter is above the floor.
  var skew = WorkerLimits.standard.clockSkewBackoff
  #expect(
    (0..<5).map { _ in skew.next(retryAfterSeconds: nil, random: { 0 }) }
      == Array(repeating: .seconds(60), count: 5))
  var halfway = WorkerLimits.standard.clockSkewBackoff
  #expect(
    (0..<6).map { _ in halfway.next(retryAfterSeconds: nil, random: { 0.5 }) }
      == [.seconds(60), .seconds(90), .seconds(150), .seconds(270), .seconds(480), .seconds(480)])
}

/// A configured clock-skew back-off starts at its floor and doubles to its cap.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aConfiguredClockSkewBackOffRunsFromItsFloorToItsCap() throws {
  var configured = try WorkerLimits(clockSkewBackoffFloorSeconds: 10, clockSkewBackoffCapSeconds: 60)
    .clockSkewBackoff
  #expect(
    (0..<5).map { _ in configured.next(retryAfterSeconds: nil, random: { 0.5 }) }
      == [.seconds(10), .seconds(15), .seconds(25), .seconds(35), .seconds(35)])
  var lowest = try WorkerLimits(clockSkewBackoffFloorSeconds: 10, clockSkewBackoffCapSeconds: 60)
    .clockSkewBackoff
  #expect(
    (0..<4).map { _ in lowest.next(retryAfterSeconds: nil, random: { 0 }) }
      == Array(repeating: .seconds(10), count: 4))
  var fixed = try WorkerLimits(clockSkewBackoffFloorSeconds: 60, clockSkewBackoffCapSeconds: 60)
    .clockSkewBackoff
  #expect(
    (0..<4).map { _ in fixed.next(retryAfterSeconds: nil, random: { 0.99 }) }
      == Array(repeating: .seconds(60), count: 4))
}
