import CerebryteCore
import Foundation
import Testing

// A node's clock drifting from the coordinator's by no more than the tolerance's drift never starts the estimate
// again, a step larger than the tolerance and the samples' widths always does, and the estimate's bound, widened by
// the drift since each sample, always holds the true offset (docs/spec/time.md, "Measurement"). Times are in milliseconds of real time, on which the coordinator's clocks run; the node's system
// and monotonic clocks run at the drift's rate, and the times an exchange gives are floored to whole milliseconds,
// as the clock guard's are.

/// SplitMix64: a small deterministic generator, so a failing seed replays the same exchanges.
private struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

/// A node whose clock reads `offset` ahead of the coordinator's at real time zero and gains `rate` of each
/// millisecond after it; a step moves its system clock and not its monotonic one.
private struct DriftingNode {
  var offset: Double
  let rate: Double

  func system(at time: Double) -> Double { offset + time * (1 + rate) }
}

/// An exchange the node signs at real time `sent`, which takes `out` to reach the coordinator, `hold` there and
/// `back` to return; and when it was received, and when it returned.
private func exchange(
  with node: DriftingNode, at sent: Double, out: Double, hold: Double, back: Double
) -> (exchange: ClockExchange, received: Double, answered: Double) {
  let received = sent + out
  let replied = received + hold
  let answered = replied + back
  let base = 1_800_000_000_000.0
  return (
    ClockExchange(
      nodeSentAt: Int64((base + node.system(at: sent)).rounded(.down)),
      coordinatorReceivedAt: Int64((base + received).rounded(.down)),
      coordinatorRepliedAt: Int64((base + replied).rounded(.down)),
      nodeReceivedAt: Int64((base + node.system(at: answered)).rounded(.down))),
    received, answered
  )
}

private func tolerance(using random: inout SeededGenerator) -> ClockOffsetTolerance {
  ClockOffsetTolerance(
    floorMilliseconds: Int64.random(in: ClockOffsetTolerance.floorRange, using: &random),
    driftPartsPerMillion: Int64.random(in: ClockOffsetTolerance.driftRange, using: &random))
}

/// The real time of each heartbeat after `start`, 1 to 60 s apart: with a round trip of up to 2 s, the next
/// exchange ends at most 62 s after this one, the interval the estimators are given.
private func nextHeartbeat(after start: Double, using random: inout SeededGenerator) -> Double {
  start + Double.random(in: 1_000...60_000, using: &random)
}

private let interval = Duration.seconds(62)

private func microseconds(_ milliseconds: Double) -> Duration { .microseconds(Int64(milliseconds * 1_000)) }

/// Delays whose round trip, at the tolerance's drift, moves the offset by no more than half the floor: the floor
/// covers the drift during the estimate's exchange and the new one's.
private func delays(within tolerance: ClockOffsetTolerance, using random: inout SeededGenerator) -> (
  out: Double, hold: Double, back: Double
) {
  let longest = Double(tolerance.floorMilliseconds) / 2 / (Double(tolerance.driftPartsPerMillion) / 1e6)
  let roundTrip = Double.random(in: 1...min(longest, 2_000), using: &random)
  let hold = Double.random(in: 0...roundTrip / 4, using: &random)
  let out = Double.random(in: 0.1...(roundTrip - hold), using: &random)
  return (out, hold, roundTrip - hold - out)
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3, 4] as [UInt64])
func aDriftWithinTheToleranceNeverStartsTheEstimateAgain(seed: UInt64) throws {
  var random = SeededGenerator(state: seed)
  for _ in 0..<200 {
    let tolerance = tolerance(using: &random)
    let drift = Double(tolerance.driftPartsPerMillion) / 1e6
    let node = DriftingNode(
      offset: Double.random(in: -3_600_000...3_600_000, using: &random),
      rate: Double.random(in: -drift...drift, using: &random))
    var estimator = ClockOffsetEstimator(
      window: Int64.random(in: 1...8, using: &random), tolerance: tolerance, interval: interval)
    var sent = 0.0
    for _ in 0..<50 {
      let (out, hold, back) = delays(within: tolerance, using: &random)
      let made = exchange(with: node, at: sent, out: out, hold: hold, back: back)
      let added = estimator.add(made.exchange, at: microseconds(made.answered))
      #expect(added == .taken(try #require(added.sample)))
      sent = nextHeartbeat(after: made.answered, using: &random)
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3, 4] as [UInt64])
func aStepPastTheToleranceAndTheWidthsAlwaysStartsTheEstimateAgain(seed: UInt64) throws {
  var random = SeededGenerator(state: seed)
  for _ in 0..<200 {
    let tolerance = tolerance(using: &random)
    let drift = Double(tolerance.driftPartsPerMillion) / 1e6
    var node = DriftingNode(
      offset: Double.random(in: -3_600_000...3_600_000, using: &random),
      rate: Double.random(in: -drift...drift, using: &random))
    let window = Int64.random(in: 1...8, using: &random)
    var estimator = ClockOffsetEstimator(window: window, tolerance: tolerance, interval: interval)
    // The window's samples, each with the real time it was made at and its round trip.
    var held: [(width: Int64, at: Double, roundTrip: Double)] = []
    var sent = 0.0
    for _ in 0..<Int.random(in: 1...12, using: &random) {
      let (out, hold, back) = delays(within: tolerance, using: &random)
      let made = exchange(with: node, at: sent, out: out, hold: hold, back: back)
      let sample = try #require(
        estimator.add(made.exchange, at: microseconds(made.answered)).sample)
      held = Array(held.suffix(Int(window) - 1))
      held.append((sample.highest - sample.lowest, made.answered, out + hold + back))
      sent = nextHeartbeat(after: made.answered, using: &random)
    }
    let (out, hold, back) = delays(within: tolerance, using: &random)
    let answered = sent + out + hold + back
    let widest = try #require(held.map(\.width).max())
    let oldest = try #require(held.map(\.at).min())
    let slowest = try #require(held.map(\.roundTrip).max())
    // The new sample is at most a round trip and 2 ms wider than its delays; the estimate is at most the widest
    // held, from the oldest held; and the offset drifts at most the drift over that span and both round trips.
    let age = answered - oldest
    let least =
      Double(tolerance.floorMilliseconds) + age * drift + Double(widest)
      + (out + hold + back + 2) + drift * (age + slowest + out + hold + back)
    let step = (least + Double.random(in: 1...10, using: &random)) * (Bool.random(using: &random) ? 1 : -1)
    node.offset += step
    let made = exchange(with: node, at: sent, out: out, hold: hold, back: back)
    let added = estimator.add(made.exchange, at: microseconds(made.answered))
    #expect(added == .restarted(try #require(added.sample)), "step \(step) past \(least)")
  }
}

/// With any delays, and gaps of up to 8 h between exchanges and before the estimate is read, the estimate's bound,
/// each sample's widened by the drift since it began, holds the node's clock less the coordinator's as it is when
/// read. Each sample is made when the coordinator received its heartbeat, by the coordinator's monotonic clock, which
/// keeps real time here.
@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3, 4] as [UInt64])
func theEstimatesBoundAlwaysHoldsTheTrueOffsetUnderDrift(seed: UInt64) throws {
  var random = SeededGenerator(state: seed)
  let eightHours = 28_800_000.0
  for _ in 0..<200 {
    let tolerance = tolerance(using: &random)
    let drift = Double(tolerance.driftPartsPerMillion) / 1e6
    let node = DriftingNode(
      offset: Double.random(in: -3_600_000...3_600_000, using: &random),
      rate: Double.random(in: -drift...drift, using: &random))
    var estimator = ClockOffsetEstimator(
      window: Int64.random(in: 1...8, using: &random), tolerance: tolerance, interval: .seconds(15))
    var sent = 0.0
    for _ in 0..<30 {
      let roundTrip = Double.random(in: 1...2_000, using: &random)
      let hold = Double.random(in: 0...roundTrip / 4, using: &random)
      let out = Double.random(in: 0.1...(roundTrip - hold), using: &random)
      let made = exchange(with: node, at: sent, out: out, hold: hold, back: roundTrip - hold - out)
      _ = estimator.add(made.exchange, at: microseconds(made.received))
      let later = Bool.random(using: &random) ? Double.random(in: 0...eightHours, using: &random) : 0
      let readAt = made.answered + later
      let estimate = try #require(estimator.estimate(at: microseconds(readAt)))
      let truth = node.system(at: readAt) - readAt
      #expect(
        abs(truth - estimate.offsetMilliseconds) < estimate.boundMilliseconds,
        "\(truth) outside \(estimate.offsetMilliseconds) ± \(estimate.boundMilliseconds)")
      let gap = Bool.random(using: &random) ? eightHours : 15_000
      sent = made.answered + Double.random(in: 1_000...gap, using: &random)
    }
  }
}
