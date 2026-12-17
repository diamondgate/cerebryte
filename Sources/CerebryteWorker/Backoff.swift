/// How long to wait before sending again after a failure: exponential from 1 s to a 30 s cap, with full jitter,
/// and never less than a `Retry-After` the coordinator gave, up to 5 minutes. Requests are retried forever: an
/// outage is never a permanent failure.
struct Backoff {
  let initial: Duration
  let cap: Duration
  /// The shortest wait: the jitter falls above it.
  let floor: Duration
  private var failures = 0

  init(initial: Duration = .seconds(1), cap: Duration = .seconds(30), floor: Duration = .zero) {
    self.initial = initial
    self.cap = cap
    self.floor = floor
  }

  /// The longest `Retry-After` honoured: a coordinator cannot park the worker.
  static let retryAfterCeiling: Int64 = 300

  /// After a refusal for the request's time window: a clock out of step is not put right in seconds.
  static let clockSkew = Backoff(initial: .seconds(60), cap: .seconds(900), floor: .seconds(60))

  /// The wait after one more failure. `random` gives a value in 0..<1.
  mutating func next(retryAfterSeconds: Int64?, random: () -> Double) -> Duration {
    let ceiling = min(cap, initial * (1 << min(failures, 5)))
    failures += 1
    let jittered = floor + (ceiling - floor) * random()
    guard let retryAfterSeconds else { return jittered }
    return max(jittered, .seconds(min(retryAfterSeconds, Self.retryAfterCeiling)))
  }
}
