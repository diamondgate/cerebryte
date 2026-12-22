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

/// What an exchange did to an estimate.
package enum ClockOffsetAddition: Equatable, Sendable {
  /// Its sample joined the window.
  case taken(ClockOffsetSample)
  /// Its sample shares no offset with the estimate, which a constant offset cannot give: a clock stepped, so the
  /// window started again with this sample alone.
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
  /// The latest samples, oldest first.
  private var samples: [ClockOffsetSample] = []

  /// - Parameter window: within ``windowRange``, which a setting is checked against; a value outside it is taken
  ///   as its nearer end.
  package init(window: Int64 = defaultWindow) {
    self.window = Self.clamped(window)
  }

  /// `window` within ``windowRange``: a value outside it is taken as its nearer end.
  package static func clamped(_ window: Int64) -> Int64 {
    min(max(window, windowRange.lowerBound), windowRange.upperBound)
  }

  /// Takes `exchange`'s sample, dropping the oldest held past the window, or every one held when the sample shares
  /// no offset with the estimate.
  package mutating func add(_ exchange: ClockExchange) -> ClockOffsetAddition {
    guard let sample = ClockOffsetSample(exchange) else { return .discarded }
    // Both bounds are strict, so bounds that only meet share no offset either.
    let restarts = estimate.map { max($0.lowest, sample.lowest) >= min($0.highest, sample.highest) } ?? false
    if restarts { samples.removeAll() }
    samples.append(sample)
    if samples.count > Int(window) { samples.removeFirst(samples.count - Int(window)) }
    return restarts ? .restarted(sample) : .taken(sample)
  }

  /// Drops every sample, as after a clock step: returns whether any was held.
  package mutating func reset() -> Bool {
    defer { samples.removeAll() }
    return !samples.isEmpty
  }

  /// The narrowest sample held, the latest of equally narrow ones; nil before any.
  package var estimate: ClockOffsetSample? {
    samples.reversed().min { $0.highest - $0.lowest < $1.highest - $1.lowest }
  }
}
