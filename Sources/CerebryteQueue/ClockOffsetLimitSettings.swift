import CerebryteCore
import CerebryteJobs

/// The limits the coordinator judges each node's clock offset by (docs/spec/time.md, "Limits"), each with a range
/// under the compiled 120 s clock tolerance, and when it suspects its own clock instead. A vault node is judged by the
/// lesser of each vault limit and the fleet's, so the vault's can never loosen them.
public struct ClockOffsetLimitSettings: Equatable, Sendable {
  /// A setting's name, as `serve` and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<ClockOffsetLimitSettings, Int64> & Sendable
  }

  /// Milliseconds either way past which a node's standing becomes `warning`.
  public var warnMilliseconds: Int64 = 1_000
  /// Milliseconds either way past which a node's standing becomes `refused`, and it is given no new work.
  public var refuseMilliseconds: Int64 = 5_000
  /// Readings in a row that move a standing, either way.
  public var samples: Int64 = 3
  public var vaultWarnMilliseconds: Int64 = 1_000
  public var vaultRefuseMilliseconds: Int64 = 2_000
  /// The share of the alive nodes measured, in percent, past which those standing `refused` at once raise
  /// `clock_offset_refused_share`: more likely the coordinator's clock is wrong than theirs. Below 100, which no
  /// share could pass.
  public var refusedSharePercent: Int64 = 50
  /// The fewest alive nodes measured for that share to count: one node alone tells nothing of the coordinator's
  /// clock, and one of two refused is the other agreeing with the coordinator.
  public var refusedShareMinimumNodes: Int64 = 3

  public init() {}

  public static let defaults = ClockOffsetLimitSettings()

  public static let warnRange: ClosedRange<Int64> = 250...30_000
  public static let refuseRange: ClosedRange<Int64> = 1_000...60_000

  public static let settings: [Setting] = [
    Setting(name: "clock_offset_warn_milliseconds", range: warnRange, keyPath: \.warnMilliseconds),
    Setting(name: "clock_offset_refuse_milliseconds", range: refuseRange, keyPath: \.refuseMilliseconds),
    Setting(name: "clock_offset_samples", range: 1...20, keyPath: \.samples),
    Setting(name: "clock_offset_vault_warn_milliseconds", range: warnRange, keyPath: \.vaultWarnMilliseconds),
    Setting(
      name: "clock_offset_vault_refuse_milliseconds", range: refuseRange, keyPath: \.vaultRefuseMilliseconds),
    Setting(name: "clock_offset_refused_share_percent", range: 10...99, keyPath: \.refusedSharePercent),
    Setting(
      name: "clock_offset_refused_share_min_nodes", range: 2...1_000, keyPath: \.refusedShareMinimumNodes),
  ]

  /// Each setting's name, its value here and its default, in the order of ``settings``.
  public var values: [(name: String, value: Int64, standard: Int64)] {
    Self.settings.map { ($0.name, self[keyPath: $0.keyPath], Self.defaults[keyPath: $0.keyPath]) }
  }

  /// Each value outside its range taken as its nearer end.
  public var clamped: ClockOffsetLimitSettings {
    var clamped = self
    for setting in Self.settings {
      clamped[keyPath: setting.keyPath] = min(
        max(self[keyPath: setting.keyPath], setting.range.lowerBound), setting.range.upperBound)
    }
    return clamped
  }

  /// Why `serve` refuses the settings.
  public struct Invalid: Error, Equatable, CustomStringConvertible {
    public let description: String
  }

  /// Refuses a setting outside its range, a refuse limit below its warn limit, and warn limits a step of the
  /// node's clock could hide under: what a step can go unseen by in an estimate, the restart tolerance over the
  /// window's span of heartbeats, must be under every warn limit.
  public func validate(
    window: Int64, restartFloorMilliseconds: Int64, restartDriftPPM: Int64
  ) throws(Invalid) {
    for setting in Self.settings where !setting.range.contains(self[keyPath: setting.keyPath]) {
      let value = self[keyPath: setting.keyPath]
      throw Invalid(
        description:
          "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
      )
    }
    for (warn, warnValue, refuse, refuseValue) in [
      (
        "clock_offset_warn_milliseconds", warnMilliseconds, "clock_offset_refuse_milliseconds",
        refuseMilliseconds
      ),
      (
        "clock_offset_vault_warn_milliseconds", vaultWarnMilliseconds,
        "clock_offset_vault_refuse_milliseconds",
        vaultRefuseMilliseconds
      ),
    ] where refuseValue < warnValue {
      throw Invalid(description: "\(refuse) is \(refuseValue); it must be at least \(warn), \(warnValue)")
    }
    let hidden = ClockOffsetTolerance(
      floorMilliseconds: restartFloorMilliseconds, driftPartsPerMillion: restartDriftPPM
    ).hiddenStepMicroseconds(window: window, interval: .seconds(JobObjects.heartbeatInterval))
    let warn = min(warnMilliseconds, vaultWarnMilliseconds)
    guard hidden < warn * 1_000 else {
      throw Invalid(
        description: """
          a clock step of up to \(hidden) microseconds can go unseen by a node's clock offset estimate \
          (clock_offset_restart_floor_milliseconds \(restartFloorMilliseconds) plus clock_offset_restart_drift_ppm \
          \(restartDriftPPM) over clock_offset_window \(window) heartbeats); it must be under \(warn) \
          milliseconds, the least of clock_offset_warn_milliseconds and clock_offset_vault_warn_milliseconds
          """)
    }
  }

  /// The limits a node is judged by: a vault node's tightened by the vault's.
  package func limits(vaultNode: Bool) -> ClockOffsetLimits {
    let fleet = ClockOffsetLimits(
      warnMilliseconds: warnMilliseconds, refuseMilliseconds: refuseMilliseconds, samples: samples)
    guard vaultNode else { return fleet }
    return fleet.tightened(
      to: ClockOffsetLimits(
        warnMilliseconds: vaultWarnMilliseconds, refuseMilliseconds: vaultRefuseMilliseconds, samples: samples
      ))
  }
}
