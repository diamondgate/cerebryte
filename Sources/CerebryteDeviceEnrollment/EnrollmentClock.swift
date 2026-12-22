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

/// What one read of the authority shows of the coordinator's clock less the device's, in whole milliseconds: within
/// ``boundMilliseconds`` of ``offsetMilliseconds``, strictly.
struct EnrollmentClockOffset: Equatable {
  /// The node's clock less the coordinator's, as every sample is.
  private let sample: ClockOffsetSample
  let offsetMilliseconds: Int64
  let boundMilliseconds: Int64

  /// The offset a read started at `sent` and answered when the monotonic clock read `answeredAt` shows, with the
  /// coordinator's `times`; nil for times no offset fits, which honest clocks cannot give.
  init?(sent: RawReading, answeredAt: Duration, times: CoordinatorTimes) {
    let exchange = ClockExchange(
      nodeSentAt: sent.milliseconds, coordinatorReceivedAt: times.receivedAt,
      coordinatorRepliedAt: times.repliedAt, nodeReceivedAt: sent.milliseconds(at: answeredAt))
    guard let sample = ClockOffsetSample(exchange) else { return nil }
    self.sample = sample
    // The coordinator's clock less the device's lies strictly between -highest and -lowest. Its midpoint is taken
    // to the millisecond, half away from zero, and the bound from that, so the two still hold it.
    let twice = -(sample.lowest + sample.highest)
    let offset = twice >= 0 ? (twice + 1) / 2 : (twice - 1) / 2
    offsetMilliseconds = offset
    boundMilliseconds = max(-sample.lowest - offset, offset + sample.highest)
  }

  /// Whether the offset is certainly further than `limit` either way: only then does the device stop, so a slow
  /// read, which widens the bound, never does.
  func isBeyond(_ limit: Int64) -> Bool { sample.lowest >= limit || sample.highest <= -limit }
}
