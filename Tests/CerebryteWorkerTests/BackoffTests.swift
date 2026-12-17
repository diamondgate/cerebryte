import Testing

@testable import CerebryteWorker

/// Exponential from 1 s to a 30 s cap with full jitter, and never less than a `Retry-After`.
@Test(.timeLimit(.minutes(1))) func backOffDoublesToACapWithFullJitter() {
  var backoff = Backoff()
  let waits = (0..<8).map { _ in backoff.next(retryAfterSeconds: nil, random: { 0.5 }) }
  #expect(
    waits == [
      .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(15),
      .seconds(15),
    ])
  var jittered = Backoff()
  #expect(jittered.next(retryAfterSeconds: nil, random: { 0 }) == .zero)
  var honoured = Backoff()
  #expect(honoured.next(retryAfterSeconds: 7, random: { 0.5 }) == .seconds(7))
  #expect(honoured.next(retryAfterSeconds: 0, random: { 0.5 }) == .seconds(1))
  // A Retry-After beyond 5 minutes is held to it: a coordinator cannot park the worker.
  var capped = Backoff()
  #expect(capped.next(retryAfterSeconds: 86_400, random: { 0.5 }) == .seconds(300))

  // After a refusal for a request's time, never less than a minute: the jitter is above the floor.
  var skew = Backoff.clockSkew
  #expect(
    (0..<5).map { _ in skew.next(retryAfterSeconds: nil, random: { 0 }) }
      == Array(repeating: .seconds(60), count: 5))
  var halfway = Backoff.clockSkew
  #expect(
    (0..<6).map { _ in halfway.next(retryAfterSeconds: nil, random: { 0.5 }) }
      == [.seconds(60), .seconds(90), .seconds(150), .seconds(270), .seconds(480), .seconds(480)])
}
