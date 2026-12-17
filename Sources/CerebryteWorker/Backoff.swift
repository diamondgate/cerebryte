/// How long to wait before sending again after a failure: exponential from 1 s to a 30 s cap, with full jitter,
/// and never less than a `Retry-After` the coordinator gave. Requests are retried forever: an outage is never a
/// permanent failure.
struct Backoff {
  static let initial: Duration = .seconds(1)
  static let cap: Duration = .seconds(30)

  private var failures = 0

  /// The wait after one more failure. `random` gives a value in 0..<1.
  mutating func next(retryAfterSeconds: Int64?, random: () -> Double) -> Duration {
    let ceiling = min(Self.cap, Self.initial * (1 << min(failures, 5)))
    failures += 1
    let jittered = ceiling * random()
    guard let retryAfterSeconds else { return jittered }
    return max(jittered, .seconds(retryAfterSeconds))
  }
}
