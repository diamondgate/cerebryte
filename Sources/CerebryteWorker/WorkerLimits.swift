import CerebryteCore
import CerebryteJobs
import CerebryteSessionClient

/// The worker's safety limits: configurable, within bounds that keep each one a limit. The roster staleness
/// bounds are compiled in.
public struct WorkerLimits: Equatable, Sendable {
  public static let answeredResultRetentionRange: ClosedRange<Int64> = 3_600...2_592_000
  public static let retryAfterCeilingRange: ClosedRange<Int64> = 30...3_600
  /// Never no wait at all, which would let a coordinator drive claims in a loop.
  public static let claimWaitMinimumRange: ClosedRange<Int64> = 1...10
  /// Starts where the minimum's range ends, so the minimum is never above the maximum; ends under the
  /// coordinator's 60 s idle timeout, so a claim is never dropped while it waits.
  public static let claimWaitMaximumRange: ClosedRange<Int64> = 10...55
  public static let clockSkewBackoffFloorRange: ClosedRange<Int64> = 10...300
  public static let clockSkewBackoffCapRange: ClosedRange<Int64> = 60...3_600
  public static let unknownPrekeyReplacementIntervalRange: ClosedRange<Int64> = 60...86_400
  public static let metricsReportIntervalRange: ClosedRange<Int64> = 15...600
  /// The coordinator's range for its `session_max_age_seconds`.
  public static let staleRosterSessionMaximumAgeRange: ClosedRange<Int64> = 300...43_200
  public static let sessionReopenMarginRange = SessionClient.reopenMarginSecondsRange
  public static let sessionCloseRetriesRange = SessionClient.closeRetriesRange
  public static let clockOffsetWindowRange = ClockOffsetEstimator.windowRange
  public static let clockOffsetRestartFloorRange = ClockOffsetTolerance.floorRange
  public static let clockOffsetRestartDriftRange = ClockOffsetTolerance.driftRange
  /// Under the compiled 120 s clock tolerance. Its lower end is raised over what a step can go unseen by in the
  /// estimate: the restart tolerance over the window's span of heartbeats, at most 1 480 ms within their ranges, so
  /// the range is never empty.
  public static let clockOffsetRefuseRange: ClosedRange<Int64> = 1_000...60_000

  /// How long a result is kept in the outbox once the coordinator has answered it.
  public let answeredResultRetentionSeconds: Int64
  /// The longest `Retry-After` honored: a coordinator cannot park the worker.
  public let retryAfterCeilingSeconds: Int64
  /// What the worker takes of the coordinator's `maximum_claim_wait_seconds`. The maximum is the longest any
  /// claim waits, and sets how long a request may go unanswered.
  public let claimWaitMinimumSeconds: Int64
  public let claimWaitMaximumSeconds: Int64
  /// The wait after a refusal for a request's time window, doubling from the floor to the cap: a clock out of
  /// step is not put right in seconds.
  public let clockSkewBackoffFloorSeconds: Int64
  public let clockSkewBackoffCapSeconds: Int64
  /// A prekey id the coordinator names that the worker does not hold is answered with a new prekey at most this
  /// often, so a coordinator naming ids faster cannot make the worker fill its disk with prekeys.
  public let unknownPrekeyReplacementIntervalSeconds: Int64
  /// How often the worker sends the coordinator its metrics.
  public let metricsReportIntervalSeconds: Int64
  /// How long after it opened the worker keeps its session while its roster is past the bound. The worker holds
  /// the session to it itself: a coordinator a newer roster revoked, which the worker cannot learn of, need not
  /// keep its own maximum age.
  public let staleRosterSessionMaximumAgeSeconds: Int64
  /// How much of the maximum age the coordinator's accept states must be left for a session to carry a request: with
  /// less, the worker closes it and opens a new one. Capped at a tenth of the stated age.
  public let sessionReopenMarginSeconds: Int64
  /// How many times a `close` sent before a new hello is sent again when no answer comes back, so the coordinator has
  /// ended the session before the hello.
  public let sessionCloseRetries: Int64
  /// The heartbeat exchanges the clock offset estimate is the narrowest of.
  public let clockOffsetWindow: Int64
  /// How far a sample's bounds may be from the estimate's, in milliseconds, plus parts per million of the time
  /// since the estimate's sample, before the estimate starts again for a step.
  public let clockOffsetRestartFloorMilliseconds: Int64
  public let clockOffsetRestartDriftPpm: Int64
  /// How far either way the worker's clock may be from the coordinator's, by its own estimate, for it to take work
  /// after it starts (docs/spec/time.md, "Limits").
  public let clockOffsetRefuseMilliseconds: Int64

  public static let standard = WorkerLimits(
    unchecked: 86_400, retryAfterCeilingSeconds: 300, claimWaitMinimumSeconds: 1,
    claimWaitMaximumSeconds: 25,
    clockSkewBackoffFloorSeconds: 60, clockSkewBackoffCapSeconds: 900,
    unknownPrekeyReplacementIntervalSeconds: 900, metricsReportIntervalSeconds: 60,
    staleRosterSessionMaximumAgeSeconds: 43_200,
    sessionReopenMarginSeconds: SessionClient.defaultReopenMarginSeconds,
    sessionCloseRetries: SessionClient.defaultCloseRetries,
    clockOffsetWindow: ClockOffsetEstimator.defaultWindow,
    clockOffsetRestartFloorMilliseconds: ClockOffsetTolerance.defaultFloorMilliseconds,
    clockOffsetRestartDriftPpm: ClockOffsetTolerance.defaultDriftPartsPerMillion,
    clockOffsetRefuseMilliseconds: 5_000)

  public init(
    answeredResultRetentionSeconds: Int64 = standard.answeredResultRetentionSeconds,
    retryAfterCeilingSeconds: Int64 = standard.retryAfterCeilingSeconds,
    claimWaitMinimumSeconds: Int64 = standard.claimWaitMinimumSeconds,
    claimWaitMaximumSeconds: Int64 = standard.claimWaitMaximumSeconds,
    clockSkewBackoffFloorSeconds: Int64 = standard.clockSkewBackoffFloorSeconds,
    clockSkewBackoffCapSeconds: Int64 = standard.clockSkewBackoffCapSeconds,
    unknownPrekeyReplacementIntervalSeconds: Int64 = standard.unknownPrekeyReplacementIntervalSeconds,
    metricsReportIntervalSeconds: Int64 = standard.metricsReportIntervalSeconds,
    staleRosterSessionMaximumAgeSeconds: Int64 = standard.staleRosterSessionMaximumAgeSeconds,
    sessionReopenMarginSeconds: Int64 = standard.sessionReopenMarginSeconds,
    sessionCloseRetries: Int64 = standard.sessionCloseRetries,
    clockOffsetWindow: Int64 = standard.clockOffsetWindow,
    clockOffsetRestartFloorMilliseconds: Int64 = standard.clockOffsetRestartFloorMilliseconds,
    clockOffsetRestartDriftPpm: Int64 = standard.clockOffsetRestartDriftPpm,
    clockOffsetRefuseMilliseconds: Int64 = standard.clockOffsetRefuseMilliseconds
  ) throws(WorkerLimitError) {
    try Self.check(
      "answered_result_retention_seconds", answeredResultRetentionSeconds, Self.answeredResultRetentionRange)
    try Self.check("retry_after_ceiling_seconds", retryAfterCeilingSeconds, Self.retryAfterCeilingRange)
    try Self.check("claim_wait_minimum_seconds", claimWaitMinimumSeconds, Self.claimWaitMinimumRange)
    try Self.check("claim_wait_maximum_seconds", claimWaitMaximumSeconds, Self.claimWaitMaximumRange)
    try Self.check(
      "clock_skew_backoff_cap_seconds", clockSkewBackoffCapSeconds, Self.clockSkewBackoffCapRange)
    // The cap's range starts above the floor's lowest value, so this range is never empty.
    let floorRange = Self.clockSkewBackoffFloorRange
    try Self.check(
      "clock_skew_backoff_floor_seconds", clockSkewBackoffFloorSeconds,
      floorRange.lowerBound...min(floorRange.upperBound, clockSkewBackoffCapSeconds))
    try Self.check(
      "unknown_prekey_replacement_interval_seconds", unknownPrekeyReplacementIntervalSeconds,
      Self.unknownPrekeyReplacementIntervalRange)
    try Self.check(
      "metrics_report_interval_seconds", metricsReportIntervalSeconds, Self.metricsReportIntervalRange)
    try Self.check(
      "stale_roster_session_maximum_age_seconds", staleRosterSessionMaximumAgeSeconds,
      Self.staleRosterSessionMaximumAgeRange)
    try Self.check(
      "session_reopen_margin_seconds", sessionReopenMarginSeconds, Self.sessionReopenMarginRange)
    try Self.check("session_close_retries", sessionCloseRetries, Self.sessionCloseRetriesRange)
    try Self.check("clock_offset_window", clockOffsetWindow, Self.clockOffsetWindowRange)
    try Self.check(
      "clock_offset_restart_floor_milliseconds", clockOffsetRestartFloorMilliseconds,
      Self.clockOffsetRestartFloorRange)
    try Self.check(
      "clock_offset_restart_drift_ppm", clockOffsetRestartDriftPpm, Self.clockOffsetRestartDriftRange)
    // A limit at or under what a step can go unseen by in the estimate could pass a clock that stepped past it.
    let hidden = ClockOffsetTolerance(
      floorMilliseconds: clockOffsetRestartFloorMilliseconds, driftPartsPerMillion: clockOffsetRestartDriftPpm
    ).hiddenStepMicroseconds(window: clockOffsetWindow, interval: .seconds(JobObjects.heartbeatInterval))
    let refuseRange = Self.clockOffsetRefuseRange
    try Self.check(
      "clock_offset_refuse_milliseconds", clockOffsetRefuseMilliseconds,
      max(refuseRange.lowerBound, hidden / 1_000 + 1)...refuseRange.upperBound)
    self.init(
      unchecked: answeredResultRetentionSeconds, retryAfterCeilingSeconds: retryAfterCeilingSeconds,
      claimWaitMinimumSeconds: claimWaitMinimumSeconds, claimWaitMaximumSeconds: claimWaitMaximumSeconds,
      clockSkewBackoffFloorSeconds: clockSkewBackoffFloorSeconds,
      clockSkewBackoffCapSeconds: clockSkewBackoffCapSeconds,
      unknownPrekeyReplacementIntervalSeconds: unknownPrekeyReplacementIntervalSeconds,
      metricsReportIntervalSeconds: metricsReportIntervalSeconds,
      staleRosterSessionMaximumAgeSeconds: staleRosterSessionMaximumAgeSeconds,
      sessionReopenMarginSeconds: sessionReopenMarginSeconds, sessionCloseRetries: sessionCloseRetries,
      clockOffsetWindow: clockOffsetWindow,
      clockOffsetRestartFloorMilliseconds: clockOffsetRestartFloorMilliseconds,
      clockOffsetRestartDriftPpm: clockOffsetRestartDriftPpm,
      clockOffsetRefuseMilliseconds: clockOffsetRefuseMilliseconds)
  }

  private init(
    unchecked retention: Int64, retryAfterCeilingSeconds: Int64, claimWaitMinimumSeconds: Int64,
    claimWaitMaximumSeconds: Int64, clockSkewBackoffFloorSeconds: Int64, clockSkewBackoffCapSeconds: Int64,
    unknownPrekeyReplacementIntervalSeconds: Int64, metricsReportIntervalSeconds: Int64,
    staleRosterSessionMaximumAgeSeconds: Int64, sessionReopenMarginSeconds: Int64, sessionCloseRetries: Int64,
    clockOffsetWindow: Int64,
    clockOffsetRestartFloorMilliseconds: Int64, clockOffsetRestartDriftPpm: Int64,
    clockOffsetRefuseMilliseconds: Int64
  ) {
    answeredResultRetentionSeconds = retention
    self.retryAfterCeilingSeconds = retryAfterCeilingSeconds
    self.claimWaitMinimumSeconds = claimWaitMinimumSeconds
    self.claimWaitMaximumSeconds = claimWaitMaximumSeconds
    self.clockSkewBackoffFloorSeconds = clockSkewBackoffFloorSeconds
    self.clockSkewBackoffCapSeconds = clockSkewBackoffCapSeconds
    self.unknownPrekeyReplacementIntervalSeconds = unknownPrekeyReplacementIntervalSeconds
    self.metricsReportIntervalSeconds = metricsReportIntervalSeconds
    self.staleRosterSessionMaximumAgeSeconds = staleRosterSessionMaximumAgeSeconds
    self.sessionReopenMarginSeconds = sessionReopenMarginSeconds
    self.sessionCloseRetries = sessionCloseRetries
    self.clockOffsetWindow = clockOffsetWindow
    self.clockOffsetRestartFloorMilliseconds = clockOffsetRestartFloorMilliseconds
    self.clockOffsetRestartDriftPpm = clockOffsetRestartDriftPpm
    self.clockOffsetRefuseMilliseconds = clockOffsetRefuseMilliseconds
  }

  private static func check(
    _ name: String, _ value: Int64, _ allowed: ClosedRange<Int64>
  ) throws(WorkerLimitError) {
    guard allowed.contains(value) else { throw WorkerLimitError(name: name, value: value, allowed: allowed) }
  }

  /// Each limit by the name it is configured and refused by.
  var settings: [(name: String, value: Int64)] {
    [
      ("answered_result_retention_seconds", answeredResultRetentionSeconds),
      ("retry_after_ceiling_seconds", retryAfterCeilingSeconds),
      ("claim_wait_minimum_seconds", claimWaitMinimumSeconds),
      ("claim_wait_maximum_seconds", claimWaitMaximumSeconds),
      ("clock_skew_backoff_floor_seconds", clockSkewBackoffFloorSeconds),
      ("clock_skew_backoff_cap_seconds", clockSkewBackoffCapSeconds),
      ("unknown_prekey_replacement_interval_seconds", unknownPrekeyReplacementIntervalSeconds),
      ("metrics_report_interval_seconds", metricsReportIntervalSeconds),
      ("stale_roster_session_maximum_age_seconds", staleRosterSessionMaximumAgeSeconds),
      ("session_reopen_margin_seconds", sessionReopenMarginSeconds),
      ("session_close_retries", sessionCloseRetries),
      ("clock_offset_window", clockOffsetWindow),
      ("clock_offset_restart_floor_milliseconds", clockOffsetRestartFloorMilliseconds),
      ("clock_offset_restart_drift_ppm", clockOffsetRestartDriftPpm),
      ("clock_offset_refuse_milliseconds", clockOffsetRefuseMilliseconds),
    ]
  }

  var clockOffsetTolerance: ClockOffsetTolerance {
    ClockOffsetTolerance(
      floorMilliseconds: clockOffsetRestartFloorMilliseconds, driftPartsPerMillion: clockOffsetRestartDriftPpm
    )
  }

  var claimWaitBounds: ClosedRange<Int64> { claimWaitMinimumSeconds...claimWaitMaximumSeconds }

  /// The first wait is the floor itself.
  var clockSkewBackoff: Backoff {
    Backoff(
      initial: .seconds(clockSkewBackoffFloorSeconds), cap: .seconds(clockSkewBackoffCapSeconds),
      floor: .seconds(clockSkewBackoffFloorSeconds))
  }
}

/// A safety limit outside its allowed range.
public struct WorkerLimitError: Error, Equatable, Sendable, CustomStringConvertible {
  public let name: String
  public let value: Int64
  public let allowed: ClosedRange<Int64>

  public var description: String {
    "\(name) is \(value); it must be from \(allowed.lowerBound) to \(allowed.upperBound)"
  }
}
