import CerebryteProtocol

/// The policy in force, and whether its liveness pair had to fall back.
public struct EffectivePolicy: Equatable, Sendable {
  public let policy: QueuePolicy
  public let livenessFallback: LivenessFallback?
}

/// How the node liveness thresholds were chosen when the bounds and tuning left lost not after suspect.
public enum LivenessFallback: String, Equatable, Sendable {
  /// Both thresholds at their defaults, clamped into their bounds and safety ranges.
  case boundedDefaults = "bounded_defaults"
  /// Both thresholds at their defaults, unclamped: no pair within the bounds was valid.
  case engineDefaults = "engine_defaults"
}

extension QueuePolicy {
  /// The policy in force (docs/spec/job-queue.md, "Tunable values"), a pure function with vectors in
  /// spec/vectors/scheduling-policy.json. A setting the roster does not bound stays at its default; any other is
  /// the tuned value, or its default when the tuning leaves it out, clamped into its bound and then its safety
  /// range. Retry steps are clamped one by one, then cut to the bound's `max_steps`.
  ///
  /// - Parameter defaults: the engine's defaults.
  public static func effective(
    defaults: QueuePolicy, bounds: SchedulingBounds?, tuning: SchedulingSettings?
  ) -> EffectivePolicy {
    var result = defaults.tuning
    for setting in settings {
      result[keyPath: setting.value] = value(of: setting, defaults: defaults, bounds: bounds, tuning: tuning)
    }
    if let bound = bounds?.retryBackoffSeconds {
      let steps = tuning?.retryBackoffSeconds ?? defaults.tuning.retryBackoff
      result.retryBackoff = steps.prefix(Int(clamping: min(bound.maxSteps, Int64(maximumRetries)))).map {
        clamp(clamp($0, into: bound.min...bound.max), into: retryBackoffSafetyRange)
      }
    }
    var fallback: LivenessFallback?
    if result.nodeLostAfter <= result.nodeSuspectAfter {
      let pair = settings.filter { [\Tuning.nodeSuspectAfter, \Tuning.nodeLostAfter].contains($0.value) }
      fallback = .boundedDefaults
      for setting in pair {
        result[keyPath: setting.value] = value(of: setting, defaults: defaults, bounds: bounds, tuning: nil)
      }
      if result.nodeLostAfter <= result.nodeSuspectAfter {
        fallback = .engineDefaults
        for setting in pair { result[keyPath: setting.value] = defaults.tuning[keyPath: setting.value] }
      }
    }
    return EffectivePolicy(policy: QueuePolicy(clamped: result), livenessFallback: fallback)
  }

  private static func value(
    of setting: Setting, defaults: QueuePolicy, bounds: SchedulingBounds?, tuning: SchedulingSettings?
  ) -> Int64 {
    let fallback = defaults.tuning[keyPath: setting.value]
    guard let bound = bounds?[keyPath: setting.bound] else { return fallback }
    let wanted = tuning?[keyPath: setting.tuned] ?? fallback
    return clamp(clamp(wanted, into: bound.min...bound.max), into: setting.safetyRange)
  }

  private static func clamp(_ value: Int64, into range: ClosedRange<Int64>) -> Int64 {
    min(max(value, range.lowerBound), range.upperBound)
  }

  /// Every setting, by its wire name.
  public var settings: SchedulingSettings {
    var settings = SchedulingSettings()
    for setting in Self.settings { settings[keyPath: setting.tuned] = tuning[keyPath: setting.value] }
    settings.retryBackoffSeconds = tuning.retryBackoff
    return settings
  }
}

extension SchedulingSettings {
  /// What a tuning object may set under `bounds`. Values are refused, never clamped: each one set must have a
  /// bound (`setting_not_tunable`) and lie within it and within its safety range (`tuning_out_of_bounds`), checked
  /// in a fixed order. Then the node liveness thresholds, if the tuning sets either, must leave lost after
  /// suspect (`invalid_tuning`).
  func check(against bounds: SchedulingBounds?, defaults: QueuePolicy) throws(QueueRejection) {
    for setting in QueuePolicy.settings {
      guard let value = self[keyPath: setting.tuned] else { continue }
      guard let bound = bounds?[keyPath: setting.bound] else { throw .settingNotTunable(setting.wireName) }
      guard (bound.min...bound.max).contains(value), setting.safetyRange.contains(value) else {
        throw .tuningOutOfBounds(setting.wireName)
      }
    }
    if let steps = retryBackoffSeconds {
      let name = QueuePolicy.retryBackoffWireName
      guard let bound = bounds?.retryBackoffSeconds else { throw .settingNotTunable(name) }
      guard steps.count <= bound.maxSteps, steps.count <= QueuePolicy.maximumRetries,
        steps.allSatisfy({
          (bound.min...bound.max).contains($0) && QueuePolicy.retryBackoffSafetyRange.contains($0)
        })
      else { throw .tuningOutOfBounds(name) }
    }
    if nodeSuspectAfterSeconds != nil || nodeLostAfterSeconds != nil,
      QueuePolicy.effective(defaults: defaults, bounds: bounds, tuning: self).livenessFallback != nil
    {
      throw .invalidTuning("node_lost_after_seconds must be greater than node_suspect_after_seconds")
    }
  }
}
