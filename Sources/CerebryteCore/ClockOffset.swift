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
/// estimate may be stale by up to the tolerance until the window moves past it.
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

  /// The gap allowed between the bounds of samples made `age` apart by the monotonic clock, in milliseconds.
  package func allowedGapMilliseconds(after age: Duration) -> Double {
    let seconds = max(0, Double(age.components.seconds) + Double(age.components.attoseconds) / 1e18)
    return Double(floorMilliseconds) + seconds * Double(driftPartsPerMillion) / 1_000
  }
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
/// the narrowest, as NTP's clock filter takes, so a slow exchange does not widen the estimate.
package struct ClockOffsetEstimator: Sendable {
  package static let defaultWindow: Int64 = 8
  package static let windowRange: ClosedRange<Int64> = 1...32

  /// The samples the estimate is the narrowest of, within ``windowRange``.
  package let window: Int64
  package let tolerance: ClockOffsetTolerance
  /// The latest samples, oldest first, each with the monotonic clock at its exchange.
  private var samples: [(sample: ClockOffsetSample, at: Duration)] = []

  /// - Parameter window: within ``windowRange``, which a setting is checked against; a value outside it is taken
  ///   as its nearer end.
  package init(window: Int64 = defaultWindow, tolerance: ClockOffsetTolerance = .standard) {
    self.window = Self.clamped(window)
    self.tolerance = tolerance
  }

  /// `window` within ``windowRange``: a value outside it is taken as its nearer end.
  package static func clamped(_ window: Int64) -> Int64 {
    min(max(window, windowRange.lowerBound), windowRange.upperBound)
  }

  /// Takes `exchange`'s sample, made when the monotonic clock read `at`, dropping the oldest held past the window,
  /// or every one held when the sample's bounds are further from the estimate's than the tolerance allows.
  package mutating func add(_ exchange: ClockExchange, at elapsed: Duration) -> ClockOffsetAddition {
    guard let sample = ClockOffsetSample(exchange) else { return .discarded }
    let restarts =
      narrowest.map { held in
        let gap = max(held.sample.lowest, sample.lowest) - min(held.sample.highest, sample.highest)
        return Double(gap) > tolerance.allowedGapMilliseconds(after: elapsed - held.at)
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

  /// The narrowest sample held, the latest of equally narrow ones; nil before any.
  package var estimate: ClockOffsetSample? { narrowest?.sample }

  private var narrowest: (sample: ClockOffsetSample, at: Duration)? {
    samples.reversed().min { $0.sample.highest - $0.sample.lowest < $1.sample.highest - $1.sample.lowest }
  }
}
