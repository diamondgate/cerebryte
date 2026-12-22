import CerebryteProtocol

/// The clocks a node reads (docs/spec/time.md, "Two clocks"): the system clock, which is raw time, and the guard
/// made over it on the node's state database, whose guarded time every verifier and all time-driven work judge by.
/// A process is composed from one, so its raw and guarded clocks are always the same system clock's.
public struct NodeClocks: Sendable {
  /// Raw time: what the node signs and measures with, and stamps its migrations and snapshots with. A
  /// ``RawClock``, so it can never judge an object, even in a test, whose system clock is also a ``VerifyingClock``.
  public let system: RawClock
  private let makeGuard: @Sendable (ClockMarkStore) throws -> ClockGuard

  init(system: any WallClock, makeGuard: @escaping @Sendable (ClockMarkStore) throws -> ClockGuard) {
    self.system = RawClock(system)
    self.makeGuard = makeGuard
  }

  /// The machine's clocks: its system clock, the monotonic clock `ContinuousClock` reads, and its boot clock.
  ///
  /// - Parameter markWriteInterval: ``ClockGuard/coordinatorMarkWriteInterval`` or
  ///   ``ClockGuard/workerMarkWriteInterval``.
  public static func machine(settings: ClockGuardSettings, markWriteInterval: Duration) -> NodeClocks {
    machine(system: SystemWallClock(), settings: settings, markWriteInterval: markWriteInterval)
  }

  /// The machine's monotonic and boot clocks, under `system`.
  static func machine(
    system: any WallClock, settings: ClockGuardSettings, markWriteInterval: Duration
  ) -> NodeClocks {
    NodeClocks(system: system) { store in
      try ClockGuard(
        store: store, system: system, monotonic: ContinuousClock(), settings: settings,
        markWriteInterval: markWriteInterval)
    }
  }

  /// `system`, a clock a test moves by hand, under a guard whose monotonic and boot clocks follow it
  /// (``ClockGuard/init(store:followingSystem:settings:markWriteInterval:)``).
  @_spi(Testing) public static func following(
    _ system: any WallClock, settings: ClockGuardSettings = .defaults, markWriteInterval: Duration
  ) -> NodeClocks {
    NodeClocks(system: system) { store in
      try ClockGuard(
        store: store, followingSystem: system, settings: settings, markWriteInterval: markWriteInterval)
    }
  }

  /// The guard over ``system`` on `database`, its mark loaded. A node whose system clock is behind the mark gets
  /// one all the same, in `holding` or `behind`.
  public func clockGuard(on database: Database) throws -> ClockGuard {
    try makeGuard(ClockMarkStore(database: database))
  }
}
