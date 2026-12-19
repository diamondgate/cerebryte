/// When the worker raises an outage, repeated fencing or refused cancels: configurable, within bounds. These are alert thresholds
/// only; the roster staleness bounds are compiled in.
public struct WorkerAlertThresholds: Equatable, Sendable {
  /// From two heartbeat intervals, so a single late answer is not an outage, to an hour: the range the
  /// coordinator allows its own `node_suspect_after`.
  public static let coordinatorUnreachableAfterRange: ClosedRange<Int64> = 30...3_600
  public static let fencedAttemptsCountRange: ClosedRange<Int64> = 1...100
  public static let fencedAttemptsWindowRange: ClosedRange<Int64> = 60...86_400
  public static let cancelRefusedAlertIntervalRange: ClosedRange<Int64> = 60...86_400
  public static let prekeyUnpublishedAfterRange: ClosedRange<Int64> = 60...86_400
  public static let prekeyChurnAlertIntervalRange: ClosedRange<Int64> = 60...86_400

  /// `coordinator_unreachable` once no heartbeat has been accepted for longer; by default 60 s, the
  /// coordinator's default `node_suspect_after`.
  public let coordinatorUnreachableAfterSeconds: Int64
  /// `attempts_fenced_repeatedly` once this many attempts were fenced within `fencedAttemptsWindowSeconds`.
  public let fencedAttemptsCount: Int64
  public let fencedAttemptsWindowSeconds: Int64
  /// `cancel_refused` at most once per attempt within this many seconds; every refusal is still counted and
  /// logged.
  public let cancelRefusedAlertIntervalSeconds: Int64
  /// `prekey_unpublished` once the coordinator has held no valid prekey of this node for this long.
  public let prekeyUnpublishedAfterSeconds: Int64
  /// `prekey_churn` at most once within this many seconds; each unknown prekey id the coordinator names is still
  /// logged.
  public let prekeyChurnAlertIntervalSeconds: Int64

  public static let standard = WorkerAlertThresholds(
    unchecked: 60, fencedAttemptsCount: 3, fencedAttemptsWindowSeconds: 3_600,
    cancelRefusedAlertIntervalSeconds: 3_600, prekeyUnpublishedAfterSeconds: 900,
    prekeyChurnAlertIntervalSeconds: 900)

  public init(
    coordinatorUnreachableAfterSeconds: Int64 = standard.coordinatorUnreachableAfterSeconds,
    fencedAttemptsCount: Int64 = standard.fencedAttemptsCount,
    fencedAttemptsWindowSeconds: Int64 = standard.fencedAttemptsWindowSeconds,
    cancelRefusedAlertIntervalSeconds: Int64 = standard.cancelRefusedAlertIntervalSeconds,
    prekeyUnpublishedAfterSeconds: Int64 = standard.prekeyUnpublishedAfterSeconds,
    prekeyChurnAlertIntervalSeconds: Int64 = standard.prekeyChurnAlertIntervalSeconds
  ) throws(WorkerAlertThresholdError) {
    try Self.check(
      "coordinator_unreachable_after_seconds", coordinatorUnreachableAfterSeconds,
      Self.coordinatorUnreachableAfterRange)
    try Self.check("fenced_attempts_count", fencedAttemptsCount, Self.fencedAttemptsCountRange)
    try Self.check(
      "fenced_attempts_window_seconds", fencedAttemptsWindowSeconds, Self.fencedAttemptsWindowRange)
    try Self.check(
      "cancel_refused_alert_interval_seconds", cancelRefusedAlertIntervalSeconds,
      Self.cancelRefusedAlertIntervalRange)
    try Self.check(
      "prekey_unpublished_after_seconds", prekeyUnpublishedAfterSeconds, Self.prekeyUnpublishedAfterRange)
    try Self.check(
      "prekey_churn_alert_interval_seconds", prekeyChurnAlertIntervalSeconds,
      Self.prekeyChurnAlertIntervalRange)
    self.init(
      unchecked: coordinatorUnreachableAfterSeconds, fencedAttemptsCount: fencedAttemptsCount,
      fencedAttemptsWindowSeconds: fencedAttemptsWindowSeconds,
      cancelRefusedAlertIntervalSeconds: cancelRefusedAlertIntervalSeconds,
      prekeyUnpublishedAfterSeconds: prekeyUnpublishedAfterSeconds,
      prekeyChurnAlertIntervalSeconds: prekeyChurnAlertIntervalSeconds)
  }

  private init(
    unchecked unreachable: Int64, fencedAttemptsCount: Int64, fencedAttemptsWindowSeconds: Int64,
    cancelRefusedAlertIntervalSeconds: Int64, prekeyUnpublishedAfterSeconds: Int64,
    prekeyChurnAlertIntervalSeconds: Int64
  ) {
    coordinatorUnreachableAfterSeconds = unreachable
    self.fencedAttemptsCount = fencedAttemptsCount
    self.fencedAttemptsWindowSeconds = fencedAttemptsWindowSeconds
    self.cancelRefusedAlertIntervalSeconds = cancelRefusedAlertIntervalSeconds
    self.prekeyUnpublishedAfterSeconds = prekeyUnpublishedAfterSeconds
    self.prekeyChurnAlertIntervalSeconds = prekeyChurnAlertIntervalSeconds
  }

  /// Each threshold by the name it is configured and refused by.
  var settings: [(name: String, value: Int64)] {
    [
      ("coordinator_unreachable_after_seconds", coordinatorUnreachableAfterSeconds),
      ("fenced_attempts_count", fencedAttemptsCount),
      ("fenced_attempts_window_seconds", fencedAttemptsWindowSeconds),
      ("cancel_refused_alert_interval_seconds", cancelRefusedAlertIntervalSeconds),
      ("prekey_unpublished_after_seconds", prekeyUnpublishedAfterSeconds),
      ("prekey_churn_alert_interval_seconds", prekeyChurnAlertIntervalSeconds),
    ]
  }

  private static func check(
    _ name: String, _ value: Int64, _ allowed: ClosedRange<Int64>
  ) throws(WorkerAlertThresholdError) {
    guard allowed.contains(value) else {
      throw WorkerAlertThresholdError(name: name, value: value, allowed: allowed)
    }
  }
}

/// An alert threshold outside its allowed range.
public struct WorkerAlertThresholdError: Error, Equatable, Sendable, CustomStringConvertible {
  public let name: String
  public let value: Int64
  public let allowed: ClosedRange<Int64>

  public var description: String {
    "\(name) is \(value); it must be from \(allowed.lowerBound) to \(allowed.upperBound)"
  }
}
