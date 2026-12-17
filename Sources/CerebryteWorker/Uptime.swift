/// Whole seconds on the worker's monotonic clock since the engine was made: for timing outages and alert
/// intervals, which a wall clock that steps would shorten or stretch.
struct Uptime: Sendable {
  private let elapsed: @Sendable () -> Duration

  init<C: Clock<Duration>>(_ clock: C) {
    let start = clock.now
    elapsed = { start.duration(to: clock.now) }
  }

  var seconds: Int64 { elapsed().components.seconds }
}
