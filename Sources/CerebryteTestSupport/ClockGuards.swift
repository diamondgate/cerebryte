@_spi(Testing) import CerebryteStorage

extension NodeClocks {
  /// A coordinator's clocks for a test: `clock` under a guard that follows it, so moving it forward is time
  /// passing, never a step, and moving it back is guarded.
  public static func coordinator(following clock: ManualClock) -> NodeClocks {
    .following(clock, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  }

  /// A worker's clocks for a test, as ``coordinator(following:)``.
  public static func worker(following clock: ManualClock) -> NodeClocks {
    .following(clock, markWriteInterval: ClockGuard.workerMarkWriteInterval)
  }
}
