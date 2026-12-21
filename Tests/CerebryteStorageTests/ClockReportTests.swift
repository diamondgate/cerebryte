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
  let (lines, alerts) = report.report([event(.started, to: .ok, seconds: 30)])
  #expect(
    lines == [
      ClockReport.Line(
        token: "clock_gap_at_start", isWarning: false,
        metadata: ["gap_seconds": "30", "state": "ok", "high_water": "1000"])
    ])
  #expect(alerts.isEmpty)
  #expect(
    report.report([event(.started, seconds: nil)]).lines.first?.metadata["gap_seconds"] == "none")
}

/// A start behind the mark by more than the limit raises `clock_behind` with how far behind it is.
@Test(.timeLimit(.minutes(1))) func aStartBehindTheMarkRaisesClockBehind() {
  var report = ClockReport(settings: .defaults)
  let alerts = report.report([event(.started, to: .behind, seconds: -600)]).alerts
  #expect(alerts == [.clockBehind(behindSeconds: 600, highWater: 1_000)])
}

/// `clock_behind` is raised once per episode: going back to `holding` and behind again does not raise it twice,
/// and an episode ends only once the clock is `ok`.
@Test(.timeLimit(.minutes(1))) func clockBehindIsRaisedOncePerEpisode() {
  var report = ClockReport(settings: .defaults)
  #expect(report.report([behind(by: 10)]).alerts == [.clockBehind(behindSeconds: 10, highWater: 1_000)])
  let holding = event(.stateChanged, from: .behind, to: .holding, seconds: 3)
  #expect(report.report([holding, behind(by: 20, from: .holding)]).alerts.isEmpty)
  #expect(report.report([backToOK]).alerts.isEmpty)
  #expect(report.report([behind(by: 30)]).alerts == [.clockBehind(behindSeconds: 30, highWater: 1_000)])
}

/// Each change of state is logged, as a warning unless it is back to `ok`.
@Test(.timeLimit(.minutes(1))) func aChangeOfStateIsAWarningUnlessBackToOK() {
  var report = ClockReport(settings: .defaults)
  let lines = report.report([behind(by: 10), backToOK]).lines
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
  let (lines, alerts) = report.report([
    event(.steppedForward, from: .ok, to: .unconfirmed, seconds: 3_600),
    event(.driftDetected, from: .ok, to: .unconfirmed, seconds: 6),
  ])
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
  let (lines, alerts) = report.report([
    event(.startUnconfirmed, seconds: 600), event(.restored, seconds: 5),
  ])
  #expect(lines.isEmpty)
  #expect(alerts.isEmpty)
}
