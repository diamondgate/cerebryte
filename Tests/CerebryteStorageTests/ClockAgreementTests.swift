import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A guard fed its node's measure of its clock against a reference, as a worker's is against the coordinator's,
// adopts a forward step only once that measure agrees, and holds guarded time to the monotonic clock's pace while
// it disputes the clock (docs/spec/time.md, "Limits"). A guard never fed one, as the coordinator's, goes on as
// before. These clocks step forward on purpose.

/// A forward step settles, but a guard fed no agreement at the settle, whether its measure disputes the clock or
/// has none, vetoes it: `step_vetoed`, once, and it stays `unconfirmed` on the old timeline. It settles again from
/// the next agreeing measure, and adopts the new time once that has held for the settle.
@Test(.timeLimit(.minutes(1)), arguments: [ClockAgreement.disputes, .unsure])
func aForwardStepIsAdoptedOnlyOnceTheMeasureAgreesAndItHasSettledSince(measure: ClockAgreement) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.clockGuard.observeAgreement(.agrees)
  node.pass(10)
  node.step(8)
  node.clockGuard.observeAgreement(measure)
  node.pass(120)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 130)
  let vetoed = try node.clockGuard.flush()
  #expect(vetoed.map(\.kind) == [.started, .steppedForward, .stateChanged, .stepVetoed])
  #expect(vetoed.last?.seconds == 8)
  node.pass(240)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.flush().isEmpty)
  node.clockGuard.observeAgreement(.agrees)
  node.pass(119)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 489)
  node.pass(1)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 498)
  _ = try node.clockGuard.flush()
  #expect(
    try node.events() == [
      "started ok", "stepped_forward", "state_changed ok unconfirmed", "step_vetoed", "step_adopted",
      "state_changed unconfirmed ok",
    ])
}

/// A step the measure agrees with throughout is adopted when it settles, as a guard fed nothing adopts it.
@Test(.timeLimit(.minutes(1))) func aForwardStepTheMeasureAgreesWithIsAdoptedWhenItSettles() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.clockGuard.observeAgreement(.unsure)
  node.pass(10)
  node.step(8)
  node.pass(60)
  node.clockGuard.observeAgreement(.agrees)
  node.pass(60)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 138)
  #expect(
    try node.clockGuard.flush().map(\.kind) == [
      .started, .steppedForward, .stateChanged, .stepAdopted, .stateChanged,
    ])
}

/// While the measure disputes the clock, guarded time advances only at the monotonic clock's pace: a clock running
/// ahead slower than the drift drain, never caught by it, moves the mark no faster than the time that passed, for a
/// whole day, and the node takes work meanwhile.
@Test(.timeLimit(.minutes(1))) func whileTheMeasureDisputesTheClockGuardedTimeKeepsTheMonotonicPace() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.clockGuard.observeAgreement(.disputes)
  for _ in 0..<8640 {
    node.slew(10, ppm: 400)
    #expect(node.state == .ok)
  }
  #expect(node.now == Fleet.start + 86_400)
  #expect(node.system.unixSeconds == Fleet.start + 86_434)
  #expect(try node.clockGuard.flush().map(\.kind) == [.started])
}

/// Creeping steps held back while the measure disputes the clock are one move of the mark once it no longer does:
/// past the backwards limit, `drift_detected`, and they settle as a step would, so the node is not left behind its
/// own clock, nor takes it up at once.
@Test(.timeLimit(.minutes(1))) func creepHeldBackWhileDisputedSettlesAsOneStepOnceTheDisputeEnds() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.clockGuard.observeAgreement(.disputes)
  for _ in 0..<3 {
    node.pass(64)
    node.step(seconds: 4)
  }
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 192)
  node.clockGuard.observeAgreement(.agrees)
  node.pass(1)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 193)
  let events = try node.clockGuard.flush()
  #expect(events.map(\.kind) == [.started, .driftDetected, .stateChanged])
  #expect(events.dropFirst().first?.seconds == 12)
  node.pass(120)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 325)
}

/// A veto is logged `clock_step_vetoed`, a warning, with how far the system clock is ahead of the old timeline and
/// the mark; it raises nothing, as the step it vetoes already did.
@Test(.timeLimit(.minutes(1))) func aVetoedStepIsLoggedAndRaisesNothing() {
  var report = ClockReport(settings: .defaults)
  let vetoed = ClockEvent(
    kind: .stepVetoed, at: Fleet.start, highWater: Fleet.start, from: nil, to: nil, seconds: 8,
    replacedHighWater: nil)
  let (lines, alerts) = report.report([vetoed], at: .zero)
  #expect(
    lines == [
      ClockReport.Line(
        token: "clock_step_vetoed", isWarning: true,
        metadata: ["step_seconds": "8", "high_water": "\(Fleet.start)"])
    ])
  #expect(alerts.isEmpty)
}
