/// One heartbeat exchange's four times, in Unix milliseconds: when the node signed the heartbeat and when it
/// received the answer, by the node's clock, and when the coordinator received it and replied, by the
/// coordinator's. Each side's later time is its earlier one plus what its monotonic clock measured between them, so
/// a step of either wall clock during the exchange does not move it (docs/spec/time.md, "Measurement").
package struct ClockExchange: Equatable, Sendable {
  package let nodeSentAt: Int64
  package let coordinatorReceivedAt: Int64
  package let coordinatorRepliedAt: Int64
  package let nodeReceivedAt: Int64

  package init(
    nodeSentAt: Int64, coordinatorReceivedAt: Int64, coordinatorRepliedAt: Int64, nodeReceivedAt: Int64
  ) {
    self.nodeSentAt = nodeSentAt
    self.coordinatorReceivedAt = coordinatorReceivedAt
    self.coordinatorRepliedAt = coordinatorRepliedAt
    self.nodeReceivedAt = nodeReceivedAt
  }
}

/// What one exchange shows of the node's clock less the coordinator's, in milliseconds: it is strictly more than
/// ``lowest`` and strictly less than ``highest``.
package struct ClockOffsetSample: Equatable, Sendable {
  package let lowest: Int64
  package let highest: Int64

  /// The largest magnitude a time may have: I-JSON's integer range, which the wire carries.
  static let largestTime: Int64 = (1 << 53) - 1

  /// The sample `exchange` gives; nil for a time outside I-JSON's range, or for an exchange no offset fits, which
  /// honest clocks cannot give.
  package init?(_ exchange: ClockExchange) {
    let times = [
      exchange.nodeSentAt, exchange.coordinatorReceivedAt, exchange.coordinatorRepliedAt,
      exchange.nodeReceivedAt,
    ]
    guard times.allSatisfy({ (-Self.largestTime...Self.largestTime).contains($0) }) else { return nil }
    // The heartbeat reached the coordinator after it was signed, and the answer the node after it was sent. Each
    // time is floored to the millisecond, so each bound is widened by one.
    let lowest = exchange.nodeSentAt - exchange.coordinatorReceivedAt - 1
    let highest = exchange.nodeReceivedAt - exchange.coordinatorRepliedAt + 1
    guard lowest < highest else { return nil }
    self.lowest = lowest
    self.highest = highest
  }

  /// The midpoint of the bounds: the estimate.
  package var offsetMilliseconds: Double { (Double(lowest) + Double(highest)) / 2 }

  /// Half the bounds' width: how far the offset can be from the estimate.
  package var boundMilliseconds: Double { (Double(highest) - Double(lowest)) / 2 }

  /// The time the exchange spent between the two nodes: the node's wait for the answer less the coordinator's
  /// time holding it. Flooring can make that -1 ms, which is taken as none.
  package var roundTripMilliseconds: Int64 { max(0, highest - lowest - 2) }
}

/// How far apart a sample's bounds may be from the estimate's and still be taken for the same offset: a floor, plus
/// what two clocks may drift apart in the time between the two samples. A step within it goes unseen, so the
/// estimate may be stale by up to the tolerance until the window moves past it. The drift is also what each held
/// sample's bounds are widened by as it ages, its dispersion.
package struct ClockOffsetTolerance: Equatable, Sendable {
  package static let defaultFloorMilliseconds: Int64 = 5
  /// From the times' resolution to a whole second, well under the limit an offset is judged by.
  package static let floorRange: ClosedRange<Int64> = 1...1_000
  /// The kernel's limit on a time service's frequency correction.
  package static let defaultDriftPartsPerMillion: Int64 = 500
  /// From above a clock oscillator's own error, tens of parts per million, to twice the default, which two clocks
  /// corrected the opposite ways may drift apart by. The same range as the clock guard's drain.
  package static let driftRange: ClosedRange<Int64> = 100...1_000
  package static let standard = ClockOffsetTolerance(
    floorMilliseconds: defaultFloorMilliseconds, driftPartsPerMillion: defaultDriftPartsPerMillion)

  package let floorMilliseconds: Int64
  package let driftPartsPerMillion: Int64

  /// Each value outside its range is taken as its nearer end.
  package init(floorMilliseconds: Int64, driftPartsPerMillion: Int64) {
    self.floorMilliseconds = min(
      max(floorMilliseconds, Self.floorRange.lowerBound), Self.floorRange.upperBound)
    self.driftPartsPerMillion = min(
      max(driftPartsPerMillion, Self.driftRange.lowerBound), Self.driftRange.upperBound)
  }

  /// The gap allowed between the bounds of samples made `age` apart by the monotonic clock, in microseconds.
  package func allowedGapMicroseconds(after age: Duration) -> Int64 {
    saturatingSum(floorMilliseconds * 1_000, driftMicroseconds(over: microseconds(age)))
  }

  /// The largest step of a clock an estimate over `window` samples made `interval` apart can miss, in microseconds:
  /// it starts again only for a step past the tolerance, so one under it leaves the estimate stale by up to that much
  /// until the window moves past it. A limit the estimate is judged by must be over it.
  package func hiddenStepMicroseconds(window: Int64, interval: Duration) -> Int64 {
    allowedGapMicroseconds(after: interval * ClockOffsetEstimator.clamped(window))
  }

  /// What the clocks may drift apart in `span` microseconds, rounded up.
  package func driftMicroseconds(over span: Int64) -> Int64 {
    let (product, overflowed) = max(0, span).multipliedReportingOverflow(by: driftPartsPerMillion)
    guard !overflowed else { return .max }
    return product / 1_000_000 + (product % 1_000_000 == 0 ? 0 : 1)
  }
}

/// `duration` in whole microseconds, rounded up; none for a negative one, and the largest for one past it.
func microseconds(_ duration: Duration) -> Int64 {
  let (seconds, attoseconds) = duration.components
  guard seconds >= 0, seconds > 0 || attoseconds > 0 else { return 0 }
  let (whole, overflowed) = seconds.multipliedReportingOverflow(by: 1_000_000)
  guard !overflowed else { return .max }
  return saturatingSum(whole, (attoseconds + 999_999_999_999) / 1_000_000_000_000)
}

/// `milliseconds` in microseconds, the largest or smallest for one past them.
func microseconds(milliseconds: Int64) -> Int64 {
  let (product, overflowed) = milliseconds.multipliedReportingOverflow(by: 1_000)
  return overflowed ? (milliseconds < 0 ? .min : .max) : product
}

func saturatingSum(_ first: Int64, _ second: Int64) -> Int64 {
  let (sum, overflowed) = first.addingReportingOverflow(second)
  return overflowed ? (second < 0 ? .min : .max) : sum
}

/// An estimate as the monotonic clock reads some time after its sample began: the sample, and its dispersion, the
/// microseconds each of its bounds is widened by for what the clocks may have drifted since, so the estimate stays
/// within its bound of the offset as it ages.
package struct ClockOffsetEstimate: Equatable, Sendable {
  package let sample: ClockOffsetSample
  package let dispersionMicroseconds: Int64

  /// The midpoint of the bounds, which the dispersion widens on both sides alike.
  package var offsetMilliseconds: Double { sample.offsetMilliseconds }

  /// How far the offset can be from the estimate: half the sample's width and its dispersion.
  package var boundMilliseconds: Double { sample.boundMilliseconds + Double(dispersionMicroseconds) / 1_000 }
}

/// What an exchange did to an estimate.
package enum ClockOffsetAddition: Equatable, Sendable {
  /// Its sample joined the window.
  case taken(ClockOffsetSample)
  /// Its sample's bounds are further from the estimate's than the tolerance, which a steady offset cannot give: a
  /// clock stepped, so the window started again with this sample alone.
  case restarted(ClockOffsetSample)
  /// No offset fits it; the estimate is as it was.
  case discarded

  package var sample: ClockOffsetSample? {
    switch self {
    case .taken(let sample), .restarted(let sample): sample
    case .discarded: nil
    }
  }
}

/// The estimate of a node's clock less the coordinator's, from the latest exchanges: of the last `window` samples,
/// the narrowest, as NTP's clock filter takes, so a slow exchange does not widen the estimate. Each is widened first
/// by its dispersion, so an old narrow sample gives way to a fresh one once the drift since makes it the wider.
package struct ClockOffsetEstimator: Sendable {
  package static let defaultWindow: Int64 = 8
  package static let windowRange: ClosedRange<Int64> = 1...32

  /// The samples the estimate is the narrowest of, within ``windowRange``.
  package let window: Int64
  package let tolerance: ClockOffsetTolerance
  /// The longest time between two samples that the drift a restart allows grows over: the window's span of
  /// exchanges at their nominal interval. Past it, a gap in the exchanges would let a step of seconds go unseen.
  private let restartAgeLimit: Duration
  /// The latest samples, oldest first, each with the monotonic clock at its exchange.
  private var samples: [(sample: ClockOffsetSample, at: Duration)] = []

  /// - Parameters:
  ///   - window: within ``windowRange``, which a setting is checked against; a value outside it is taken as its
  ///     nearer end.
  ///   - interval: the nominal time between exchanges.
  package init(window: Int64 = defaultWindow, tolerance: ClockOffsetTolerance = .standard, interval: Duration)
  {
    self.window = Self.clamped(window)
    self.tolerance = tolerance
    restartAgeLimit = interval * Int(self.window)
  }

  /// `window` within ``windowRange``: a value outside it is taken as its nearer end.
  package static func clamped(_ window: Int64) -> Int64 {
    min(max(window, windowRange.lowerBound), windowRange.upperBound)
  }

  /// Takes `exchange`'s sample, made when the monotonic clock read `at`, dropping the oldest held past the window,
  /// or every one held when the sample's bounds are further from the estimate's than the tolerance allows. `at` is
  /// no earlier than the exchange began and no later than its sample's width after: the dispersion counts the width
  /// with the age.
  package mutating func add(_ exchange: ClockExchange, at elapsed: Duration) -> ClockOffsetAddition {
    guard let sample = ClockOffsetSample(exchange) else { return .discarded }
    let restarts =
      narrowest(at: elapsed).map { held in
        let gap = max(held.sample.lowest, sample.lowest) - min(held.sample.highest, sample.highest)
        let age = min(elapsed - held.at, restartAgeLimit)
        return microseconds(milliseconds: gap) > tolerance.allowedGapMicroseconds(after: age)
      } ?? false
    if restarts { samples.removeAll() }
    samples.append((sample, elapsed))
    if samples.count > Int(window) { samples.removeFirst(samples.count - Int(window)) }
    return restarts ? .restarted(sample) : .taken(sample)
  }

  /// Drops every sample, as after a clock step: returns whether any was held.
  package mutating func reset() -> Bool {
    defer { samples.removeAll() }
    return !samples.isEmpty
  }

  /// The estimate as the monotonic clock reads `now`: the narrowest sample held once each is widened by its
  /// dispersion, the latest of equally narrow ones; nil before any.
  package func estimate(at now: Duration) -> ClockOffsetEstimate? {
    narrowest(at: now).map { ClockOffsetEstimate(sample: $0.sample, dispersionMicroseconds: $0.dispersion) }
  }

  private func narrowest(at now: Duration) -> (sample: ClockOffsetSample, at: Duration, dispersion: Int64)? {
    let widened = samples.reversed().map { held in
      let width = microseconds(milliseconds: held.sample.highest - held.sample.lowest)
      let dispersion = tolerance.driftMicroseconds(over: saturatingSum(microseconds(now - held.at), width))
      return (held.sample, held.at, dispersion, saturatingSum(width, saturatingSum(dispersion, dispersion)))
    }
    return widened.min { $0.3 < $1.3 }.map { ($0.0, $0.1, $0.2) }
  }
}

/// What one exchange shows of the coordinator's clock less the node's, in whole milliseconds, as a device measures it
/// from its read of the authority as it enrolls (docs/spec/time.md, "Enrollment"): strictly within
/// ``boundMilliseconds`` of ``offsetMilliseconds``.
package struct EnrollmentClockOffset: Equatable, Sendable {
  /// The node's clock less the coordinator's, as every sample is.
  private let sample: ClockOffsetSample
  package let offsetMilliseconds: Int64
  package let boundMilliseconds: Int64

  /// Nil for times no offset fits, which honest clocks cannot give.
  package init?(_ exchange: ClockExchange) {
    guard let sample = ClockOffsetSample(exchange) else { return nil }
    self.sample = sample
    // The coordinator's clock less the node's lies strictly between -highest and -lowest. Its midpoint is taken to
    // the millisecond, half away from zero, and the bound from that, so the two still hold it.
    let twice = -(sample.lowest + sample.highest)
    let offset = twice >= 0 ? (twice + 1) / 2 : (twice - 1) / 2
    offsetMilliseconds = offset
    boundMilliseconds = max(-sample.lowest - offset, offset + sample.highest)
  }

  /// Whether the offset is certainly further than `limit` either way: only then does the device stop, so a slow
  /// read, which widens the sample, never does.
  package func isBeyond(_ limit: Int64) -> Bool { sample.lowest >= limit || sample.highest <= -limit }
}

/// What a session handshake shows of the responder's clock less the initiator's, in whole seconds (docs/spec/time.md,
/// "Sessions"). The responder read its clock for the accept's whole-second `issued_at` somewhere between the hello
/// and the initiator's check of the accept, so the offset is strictly between `issued_at` less the check's time and
/// `issued_at` plus a second less the hello's: ``offsetSeconds`` is the midpoint to the nearest second, and the offset
/// within ``boundSeconds`` of it either way.
package struct HandshakeClockOffset: Equatable, Sendable {
  package let offsetSeconds: Int64
  package let boundSeconds: Int64

  /// - Parameters:
  ///   - helloAtMilliseconds: the initiator's clock before it signed the hello, in whole Unix milliseconds.
  ///   - elapsedMilliseconds: what its monotonic clock measured from then to the accept's check, rounded up.
  ///   - acceptIssuedAt: the accept's `issued_at`, Unix seconds.
  package init(helloAtMilliseconds: Int64, elapsedMilliseconds: Int64, acceptIssuedAt: Int64) {
    let issuedAt = saturatingProduct(acceptIssuedAt, 1_000)
    // The hello was read at its whole millisecond or up to one later, and the check at most `elapsed` after.
    let lowest = saturatingSum(
      saturatingSum(issuedAt, -helloAtMilliseconds), saturatingSum(-1, -max(0, elapsedMilliseconds)))
    let highest = saturatingSum(saturatingSum(issuedAt, 1_000), -helloAtMilliseconds)
    // The midpoint, (lowest + highest) / 2000 seconds, to the nearest second, a half taken up.
    let offset = floorDivision(saturatingSum(saturatingSum(lowest, highest), 1_000), 2_000)
    let center = saturatingProduct(offset, 1_000)
    offsetSeconds = offset
    boundSeconds = ceilingDivision(
      max(saturatingSum(highest, -center), saturatingSum(center, -lowest)), 1_000)
  }
}

func saturatingProduct(_ first: Int64, _ second: Int64) -> Int64 {
  let (product, overflowed) = first.multipliedReportingOverflow(by: second)
  return overflowed ? ((first < 0) != (second < 0) ? .min : .max) : product
}

/// `dividend / divisor` rounded down, for a positive divisor.
private func floorDivision(_ dividend: Int64, _ divisor: Int64) -> Int64 {
  let quotient = dividend / divisor
  return dividend % divisor != 0 && dividend < 0 ? quotient - 1 : quotient
}

/// `dividend / divisor` rounded up, for a positive divisor.
private func ceilingDivision(_ dividend: Int64, _ divisor: Int64) -> Int64 {
  let quotient = dividend / divisor
  return dividend % divisor != 0 && dividend > 0 ? quotient + 1 : quotient
}
