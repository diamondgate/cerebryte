import CerebryteCore
import CerebryteProtocol
import CerebryteStorage

/// How far a device's clock may be from the coordinator's for it to enroll, and the monotonic clock it times its
/// read of the authority on, which measures the two (docs/spec/time.md, "Enrollment").
package struct EnrollmentClockCheck: Sendable {
  /// Either way, in milliseconds.
  package let limitMilliseconds: Int64
  /// The device's monotonic clock.
  package let elapsed: @Sendable () -> Duration

  package init(limitMilliseconds: Int64, elapsed: @escaping @Sendable () -> Duration) {
    self.limitMilliseconds = limitMilliseconds
    self.elapsed = elapsed
  }

  /// The monotonic clock, then the raw time of `signingClock`: the start of the read, never measured short.
  func start(on signingClock: any SigningClock) -> RawReading {
    let elapsed = elapsed()
    return RawReading(instant: SigningInstant(signingClock), elapsed: elapsed)
  }
}

/// The exchange a read of the authority started at `sent`, and answered when the monotonic clock read `answeredAt`,
/// makes with the coordinator's `times`, the device as the node.
func authorityExchange(sent: RawReading, answeredAt: Duration, times: CoordinatorTimes) -> ClockExchange {
  ClockExchange(
    nodeSentAt: sent.milliseconds, coordinatorReceivedAt: times.receivedAt,
    coordinatorRepliedAt: times.repliedAt, nodeReceivedAt: sent.milliseconds(at: answeredAt))
}
