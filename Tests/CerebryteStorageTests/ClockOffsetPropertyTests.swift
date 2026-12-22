import CerebryteCore
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// Whatever the two clocks' offset, the delays each way and the coordinator's hold, and however either system clock
// is stepped during an exchange, the offset an exchange's raw readings give bounds the true offset strictly, and so
// does the estimate (docs/spec/time.md, "Measurement").
//
// Times are on a grid of 2^-18 s, which a system clock's Double and a monotonic clock's attoseconds both hold
// exactly, so the true offset is known exactly; and some fall on whole milliseconds, which flooring is tested at.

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

/// Grid units in a second.
private let unitsPerSecond: Int64 = 1 << 18

/// A span of grid units on the monotonic clock: 2^-18 s is 5^18 attoseconds.
private func duration(units: Int64) -> Duration {
  Duration(
    secondsComponent: units / unitsPerSecond,
    attosecondsComponent: (units % unitsPerSecond) * 3_814_697_265_625)
}

/// One side of the exchange: its system clock and a monotonic clock of its own.
private struct Side {
  let node: GuardedNode

  /// Time passes, on both clocks.
  func pass(units: Int64) {
    node.system.advance(by: TimeInterval(units) / TimeInterval(unitsPerSecond))
    node.monotonic.advance(by: duration(units: units))
  }

  /// The system clock alone moves, unread.
  func step(units: Int64) { node.system.advance(by: TimeInterval(units) / TimeInterval(unitsPerSecond)) }
}

/// Raw time at `reading`, in grid units: exact, since it is on the grid.
private func units(_ reading: RawReading) -> Int64 {
  Int64(reading.instant.date.timeIntervalSince1970 * TimeInterval(unitsPerSecond))
}

/// From 1 to `longest` grid units, as often under a millisecond as over a second: of a random power of two, a
/// random part, so flooring to milliseconds matters as often as it can.
private func span(upTo longest: Int64, using random: inout SeededGenerator) -> Int64 {
  let scale = Int64(1) << Int64.random(in: 0...Int64(longest.trailingZeroBitCount), using: &random)
  return Int64.random(in: 1...scale, using: &random)
}

/// Whether `sample` bounds an offset of `units` grid units strictly.
private func bounds(_ sample: ClockOffsetSample, _ units: Int64) -> Bool {
  sample.lowest * unitsPerSecond < units * 1_000 && units * 1_000 < sample.highest * unitsPerSecond
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3] as [UInt64])
func anExchangeBoundsTheTrueOffsetWhateverItsDelaysAndSteps(seed: UInt64) throws {
  var random = SeededGenerator(state: seed)
  let directories = (try TemporaryDirectory(), try TemporaryDirectory())
  let node = Side(node: try GuardedNode(in: directories.0, system: ManualClock(Fleet.start)))
  let coordinator = Side(node: try GuardedNode(in: directories.1, system: ManualClock(Fleet.start)))
  let second = unitsPerSecond
  for _ in 0..<200 {
    // A new offset, of up to an hour either way, which holds for a window's exchanges.
    node.step(units: Int64.random(in: -3_600 * second...3_600 * second, using: &random))
    var estimator = ClockOffsetEstimator(
      window: Int64.random(in: 1...8, using: &random), interval: .seconds(15))
    var offset: Int64?
    for _ in 0..<Int.random(in: 1...8, using: &random) {
      // Each way takes at least a grid unit and up to 2 s; the coordinator holds it for up to half a second. Each
      // system clock is stepped once during the exchange, after its first reading, and set back after it.
      let out = span(upTo: 2 * second, using: &random)
      let hold = span(upTo: second / 2, using: &random) - 1
      let back = span(upTo: 2 * second, using: &random)
      let steps = (
        Int64.random(in: -60 * second...60 * second, using: &random),
        Int64.random(in: -60 * second...60 * second, using: &random)
      )
      let signed = node.node.clockGuard.rawReading()
      node.step(units: steps.0)
      node.pass(units: out)
      coordinator.pass(units: out)
      let received = coordinator.node.clockGuard.rawReading()
      coordinator.step(units: steps.1)
      node.pass(units: hold)
      coordinator.pass(units: hold)
      let replied = received.milliseconds(at: coordinator.node.clockGuard.elapsed)
      node.pass(units: back)
      coordinator.pass(units: back)
      let exchange = ClockExchange(
        nodeSentAt: signed.milliseconds, coordinatorReceivedAt: received.milliseconds,
        coordinatorRepliedAt: replied, nodeReceivedAt: signed.milliseconds(at: node.node.clockGuard.elapsed))
      node.step(units: -steps.0)
      coordinator.step(units: -steps.1)
      // The node's clock less the coordinator's when it signed, which the coordinator's clock read `out` later.
      let truth = units(signed) - (units(received) - out)
      #expect(offset == nil || offset == truth)
      offset = truth
      let added = estimator.add(exchange, at: node.node.clockGuard.elapsed)
      // A constant offset never starts the window again.
      #expect(added == .taken(try #require(added.sample)))
      let sample = try #require(added.sample)
      #expect(bounds(sample, truth))
      #expect(bounds(try #require(estimator.estimate(at: node.node.clockGuard.elapsed)).sample, truth))
      #expect(sample.roundTripMilliseconds * second <= (out + back) * 1_000 + 2 * second)
    }
  }
}
