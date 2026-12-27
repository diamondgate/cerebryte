import Testing

@testable import CerebryteStorage

// What the coordinator and a worker log and raise for their clock guard's events (docs/operations.md, "Time sync").

private func event(
  _ kind: ClockEvent.Kind, from: ClockState? = nil, to: ClockState? = nil, seconds: Int64?,
  highWater: Int64 = 1_000
) -> ClockEvent {
  ClockEvent(
    kind: kind, at: 1_000, highWater: highWater, from: from, to: to, seconds: seconds, replacedHighWater: nil)
}

private func behind(by seconds: Int64, from: ClockState = .ok) -> ClockEvent {
  event(.stateChanged, from: from, to: .behind, seconds: seconds)
}

private let backToOK = event(.stateChanged, from: .behind, to: .ok, seconds: 0)

/// A start logs how far the system clock is ahead of the stored mark, and the state it starts in.
@Test(.timeLimit(.minutes(1))) func aStartLogsItsGapAndRaisesNothingWhenAhead() {
  var report = ClockReport(settings: .defaults)
  let (lines, alerts) = report.report([event(.started, to: .ok, seconds: 30)], at: .zero)
  #expect(
    lines == [
      ClockReport.Line(
        token: "clock_gap_at_start", isWarning: false,
        metadata: ["gap_seconds": "30", "state": "ok", "high_water": "1000"])
    ])
  #expect(alerts.isEmpty)
  #expect(
    report.report([event(.started, seconds: nil)], at: .zero).lines.first?.metadata["gap_seconds"] == "none")
}

/// A start behind the mark by more than the limit raises `clock_behind` with how far behind it is.
@Test(.timeLimit(.minutes(1))) func aStartBehindTheMarkRaisesClockBehind() {
  var report = ClockReport(settings: .defaults)
  let alerts = report.report([event(.started, to: .behind, seconds: -600)], at: .zero).alerts
  #expect(alerts == [.clockBehind(behindSeconds: 600, highWater: 1_000)])
}

/// `clock_behind` is raised once per episode: going back to `holding` and behind again does not raise it twice,
/// and an episode ends only once the clock is `ok`.
@Test(.timeLimit(.minutes(1))) func clockBehindIsRaisedOncePerEpisode() {
  var report = ClockReport(settings: .defaults)
  #expect(
    report.report([behind(by: 10)], at: .zero).alerts == [.clockBehind(behindSeconds: 10, highWater: 1_000)])
  let holding = event(.stateChanged, from: .behind, to: .holding, seconds: 3)
  #expect(report.report([holding, behind(by: 20, from: .holding)], at: .zero).alerts.isEmpty)
  #expect(report.report([backToOK], at: .zero).alerts.isEmpty)
  #expect(
    report.report([behind(by: 30)], at: .zero).alerts == [.clockBehind(behindSeconds: 30, highWater: 1_000)])
}

/// Each change of state is logged, as a warning unless it is back to `ok`.
@Test(.timeLimit(.minutes(1))) func aChangeOfStateIsAWarningUnlessBackToOK() {
  var report = ClockReport(settings: .defaults)
  let lines = report.report([behind(by: 10), backToOK], at: .zero).lines
  #expect(lines.map(\.token) == ["clock_state_changed", "clock_state_changed"])
  #expect(lines.map(\.isWarning) == [true, false])
  #expect(
    lines.first?.metadata == ["from": "ok", "to": "behind", "behind_seconds": "10", "high_water": "1000"])
}

/// A forward step, or creeping steps that add up to one, is logged and raises `clock_stepped_forward` every time,
/// with the step and the settle it waits for.
@Test(.timeLimit(.minutes(1))) func aForwardStepRaisesClockSteppedForwardEveryTime() throws {
  var settings = ClockGuardSettings()
  settings.stepSettleSeconds = 300
  var report = ClockReport(settings: settings)
  let (lines, alerts) = report.report(
    [
      event(.steppedForward, from: .ok, to: .unconfirmed, seconds: 3_600),
      event(.driftDetected, from: .ok, to: .unconfirmed, seconds: 6),
    ], at: .zero)
  #expect(
    alerts == [
      .clockSteppedForward(stepSeconds: 3_600, settleSeconds: 300),
      .clockSteppedForward(stepSeconds: 6, settleSeconds: 300),
    ])
  #expect(lines.map { $0.metadata["cause"] } == ["step", "drift"])
  let first = try #require(lines.first)
  #expect(first.token == "clock_stepped_forward")
  #expect(first.isWarning)
  #expect(first.metadata["step_seconds"] == "3600")
  #expect(first.metadata["settle_seconds"] == "300")
}

/// A start the guard could not confirm, and a restore, add no line of their own: the start's line says the state,
/// and a restore's event is written with the node stopped.
@Test(.timeLimit(.minutes(1))) func anUnconfirmedStartAndARestoreAddNoLine() {
  var report = ClockReport(settings: .defaults)
  let (lines, alerts) = report.report(
    [
      event(.startUnconfirmed, seconds: 600), event(.restored, seconds: 5),
    ], at: .zero)
  #expect(lines.isEmpty)
  #expect(alerts.isEmpty)
}

/// A state change a reading that ran out of tries caused, or the next reading within the spread limit ended, is
/// logged once a minute for each change, by the monotonic clock, with how many were left out since: a process
/// starved of CPU can flap between them at every reading. Every other change is logged, and every alert raised.
@Test(.timeLimit(.minutes(1))) func aStateChangeByAnExhaustedReadingIsLoggedOncePerWindow() {
  func exhausted(_ from: ClockState, _ to: ClockState, seconds: Int64 = 0) -> ClockEvent {
    var changed = event(.stateChanged, from: from, to: to, seconds: seconds)
    changed.byExhaustedReading = true
    return changed
  }
  var report = ClockReport(settings: .defaults)
  let flap = [exhausted(.ok, .unconfirmed), exhausted(.unconfirmed, .ok)]
  let first = report.report(flap, at: .zero).lines
  #expect(first.map(\.token) == ["clock_state_changed", "clock_state_changed"])
  #expect(
    first.map { [$0.metadata["from"], $0.metadata["to"], $0.metadata["suppressed"]] } == [
      ["ok", "unconfirmed", "0"], ["unconfirmed", "ok", "0"],
    ])
  #expect(report.report(flap + flap, at: .seconds(59)).lines.isEmpty)
  #expect(report.report([backToOK], at: .seconds(59)).lines.map { $0.metadata["suppressed"] } == [nil])
  #expect(
    report.report(flap, at: .seconds(60)).lines.map { $0.metadata["suppressed"] } == ["2", "2"])

  let intoBehind = exhausted(.unconfirmed, .behind, seconds: 10)
  let entered = report.report([intoBehind], at: .seconds(100))
  #expect(entered.lines.count == 1)
  #expect(entered.alerts == [.clockBehind(behindSeconds: 10, highWater: 1_000)])
  let again = report.report([backToOK, intoBehind], at: .seconds(101))
  #expect(again.lines.map { $0.metadata["to"] } == ["ok"])
  #expect(again.alerts == [.clockBehind(behindSeconds: 10, highWater: 1_000)])
}
