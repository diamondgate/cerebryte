import CerebryteProtocol
import Foundation
import Testing

@testable import CerebryteQueue

// The effective policy (docs/spec/job-queue.md, "Tunable values"): the tuning, or each default, clamped into the
// roster's bounds and then the safety range; and what a tuning object may set.

private let wide = TuningBound(min: 1, max: 86_400)

/// Bounds for every setting, wide enough to hold every safety range.
private let everyBound = SchedulingBounds(
  offerTimeoutSeconds: wide, maximumClaimWaitSeconds: wide, sweepIntervalSeconds: wide,
  nodeSuspectAfterSeconds: wide, nodeLostAfterSeconds: wide, runtimeGraceSeconds: wide, queuedLimit: wide,
  liveAttemptLimit: wide, waitingClaimsPerNode: wide, unstartedOffersPerNode: wide,
  abandonedOffersBeforeExclusion: wide, retryBackoffSeconds: BackoffBound(min: 1, max: 86_400, maxSteps: 10))

private func effective(
  _ bounds: SchedulingBounds?, _ tuning: SchedulingSettings?, defaults: QueuePolicy = QueuePolicy()
) -> EffectivePolicy {
  QueuePolicy.effective(defaults: defaults, bounds: bounds, tuning: tuning)
}

/// The names of the settings table are the wire keys of the tuning body and of the roster's bounds.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theSettingsTableNamesEveryTunableByItsWireKey() throws {
  let settings =
    try JSONSerialization.jsonObject(
      with: try JSONEncoder().encode(QueuePolicy().settings)) as? [String: Any]
  let bounds = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(everyBound)) as? [String: Any]
  let names = Set(QueuePolicy.settings.map(\.wireName) + [QueuePolicy.retryBackoffWireName])
  #expect(Set(try #require(settings).keys) == names)
  #expect(Set(try #require(bounds).keys) == names)
  #expect(names.count == 12)
  for setting in QueuePolicy.settings {
    #expect(QueuePolicy.safetyRanges[setting.name] == setting.safetyRange)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func withNoBoundsEverySettingIsItsDefaultWhateverTheTuning() {
  var tuning = SchedulingSettings()
  tuning.offerTimeoutSeconds = 90
  tuning.retryBackoffSeconds = [10]
  #expect(effective(nil, nil).policy == QueuePolicy())
  #expect(effective(nil, tuning).policy == QueuePolicy())
  // A roster that bounds other settings leaves this one pinned too.
  #expect(effective(SchedulingBounds(queuedLimit: wide), tuning).policy == QueuePolicy())
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTunedValueWithinItsBoundsIsUsedAndAnAbsentOneTakesItsDefault() {
  var tuning = SchedulingSettings()
  tuning.offerTimeoutSeconds = 90
  let bounds = SchedulingBounds(
    offerTimeoutSeconds: TuningBound(min: 30, max: 300), queuedLimit: TuningBound(min: 1, max: 100))
  let result = effective(bounds, tuning)
  #expect(result.policy.offerTimeout == 90)
  #expect(result.policy.queuedLimit == 20)
  #expect(result.livenessFallback == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func valuesOutsideTheBoundsAreClampedIntoThemFromBothSides() {
  let bounds = SchedulingBounds(
    offerTimeoutSeconds: TuningBound(min: 30, max: 45), queuedLimit: TuningBound(min: 40, max: 50))
  var tuning = SchedulingSettings()
  tuning.offerTimeoutSeconds = 90
  let result = effective(bounds, tuning)
  #expect(result.policy.offerTimeout == 45)
  // The default, 20, is below the bounds: the baseline is the default clamped into them.
  #expect(result.policy.queuedLimit == 40)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func retryStepsAreRaisedIntoTheSafetyRangeAfterTheBounds() {
  let bounds = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 0, max: 0, maxSteps: 2))
  #expect(effective(bounds, nil).policy.retryBackoff == [1, 1])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theSafetyRangeAppliesAfterTheBounds() {
  let bounds = SchedulingBounds(
    offerTimeoutSeconds: TuningBound(min: 1, max: 5),
    runtimeGraceSeconds: TuningBound(min: 100_000, max: 200_000))
  let result = effective(bounds, nil)
  #expect(result.policy.offerTimeout == 10)
  #expect(result.policy.runtimeGrace == 86_400)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func retryStepsAreClampedThenTruncatedToTheBoundsSteps() {
  var tuning = SchedulingSettings()
  tuning.retryBackoffSeconds = [30, 120, 7_200]
  let bounds = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 60, max: 3_600, maxSteps: 2))
  #expect(effective(bounds, tuning).policy.retryBackoff == [60, 120])
  #expect(effective(bounds, nil).policy.retryBackoff == [60, 120])
  let none = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 60, max: 3_600, maxSteps: 0))
  #expect(effective(none, nil).policy.retryBackoff == [])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBrokenLivenessPairWithBothBoundedRaisesLostJustAboveSuspect() {
  let pair = SchedulingBounds(
    nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300),
    nodeLostAfterSeconds: TuningBound(min: 120, max: 900))
  var tuning = SchedulingSettings()
  tuning.nodeSuspectAfterSeconds = 200
  let result = effective(pair, tuning)
  #expect(result.livenessFallback == .adjustedWithinBounds)
  #expect(result.policy.nodeSuspectAfter == 200)
  #expect(result.policy.nodeLostAfter == 201)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBrokenLivenessPairLowersSuspectWhenLostCannotRiseAboveIt() {
  let pair = SchedulingBounds(
    nodeSuspectAfterSeconds: TuningBound(min: 30, max: 100),
    nodeLostAfterSeconds: TuningBound(min: 50, max: 60))
  // Defaults: suspect 60 and lost 180, clamped to 60.
  let defaults = effective(pair, nil)
  #expect(defaults.livenessFallback == .adjustedWithinBounds)
  #expect(defaults.policy.nodeSuspectAfter == 59)
  #expect(defaults.policy.nodeLostAfter == 60)
  var tuning = SchedulingSettings()
  tuning.nodeSuspectAfterSeconds = 100
  let tuned = effective(pair, tuning)
  #expect(tuned.policy.nodeSuspectAfter == 59)
  #expect(tuned.policy.nodeLostAfter == 60)
  // Lost bounded below its safety range is raised to 60 first, which is then the most it can be.
  let raised = effective(
    SchedulingBounds(
      nodeSuspectAfterSeconds: TuningBound(min: 30, max: 70),
      nodeLostAfterSeconds: TuningBound(min: 10, max: 59)),
    nil)
  #expect(raised.livenessFallback == .adjustedWithinBounds)
  #expect(raised.policy.nodeSuspectAfter == 59)
  #expect(raised.policy.nodeLostAfter == 60)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aBrokenLivenessPairWithOneBoundedFallsBackToTheBoundedDefaultsThenTheEngines() {
  var tuning = SchedulingSettings()
  tuning.nodeSuspectAfterSeconds = 200
  let bounded = effective(SchedulingBounds(nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300)), tuning)
  #expect(bounded.livenessFallback == .boundedDefaults)
  #expect(bounded.policy.nodeSuspectAfter == 60)
  #expect(bounded.policy.nodeLostAfter == 180)
  // Suspect is not bounded and lost can be at most 50, raised to 60 by its safety range: no pair within the
  // bounds is valid, so both take the engine's defaults.
  let unbounded = effective(SchedulingBounds(nodeLostAfterSeconds: TuningBound(min: 30, max: 50)), nil)
  #expect(unbounded.livenessFallback == .engineDefaults)
  #expect(unbounded.policy.nodeSuspectAfter == 60)
  #expect(unbounded.policy.nodeLostAfter == 180)
}

/// Roster load refuses bounds with no valid pair, so this is for the pure function alone: it still never
/// returns a pair with lost not after suspect, or one outside the bounds.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func boundsWithNoValidPairFallBackToTheEngineDefaults() {
  let none = SchedulingBounds(
    nodeSuspectAfterSeconds: TuningBound(min: 300, max: 600),
    nodeLostAfterSeconds: TuningBound(min: 120, max: 300))
  let result = effective(none, nil)
  #expect(result.livenessFallback == .engineDefaults)
  #expect(result.policy.nodeSuspectAfter == 60)
  #expect(result.policy.nodeLostAfter == 180)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDefaultsAreTheQueuesBasePolicy() throws {
  var base = QueuePolicy.Tuning()
  base.offerTimeout = 120
  let defaults = try QueuePolicy(base)
  #expect(
    effective(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 300)), nil, defaults: defaults)
      .policy.offerTimeout == 120)
}

// MARK: - What a tuning may set

private func check(
  _ change: (inout SchedulingSettings) -> Void, against bounds: SchedulingBounds? = everyBound
) throws(QueueRejection) {
  var tuning = SchedulingSettings()
  change(&tuning)
  try tuning.check(against: bounds, defaults: QueuePolicy())
}

/// Each setting at min − 1, min, max and max + 1 of a bound inside its safety range.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: QueuePolicy.settings.map(\.wireName))
func everySettingIsRefusedJustOutsideItsBoundsAndTakenAtThem(name: String) throws {
  let setting = try #require(QueuePolicy.settings.first { $0.wireName == name })
  let bound = TuningBound(min: setting.safetyRange.lowerBound + 1, max: setting.safetyRange.lowerBound + 3)
  var bounds = SchedulingBounds()
  bounds[keyPath: setting.bound] = bound
  for (value, accepted) in [
    (bound.min - 1, false), (bound.min, true), (bound.max, true), (bound.max + 1, false),
  ] {
    let tuned = { () throws(QueueRejection) in
      try check({ $0[keyPath: setting.tuned] = value }, against: bounds)
    }
    if accepted {
      #expect(throws: Never.self, "\(name) = \(value)") { try tuned() }
    } else {
      #expect(throws: QueueRejection.tuningOutOfBounds(name), "\(name) = \(value)") { try tuned() }
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aValueInsideTheBoundsButOutsideTheSafetyRangeIsRefused() {
  #expect(throws: QueueRejection.tuningOutOfBounds("offer_timeout_seconds")) {
    try check { $0.offerTimeoutSeconds = 5 }
  }
  #expect(throws: QueueRejection.tuningOutOfBounds("retry_backoff_seconds")) {
    try check { $0.retryBackoffSeconds = [30, 86_401] }
  }
  // Within bounds that reach below the safety range.
  #expect(throws: QueueRejection.tuningOutOfBounds("retry_backoff_seconds")) {
    try check(
      { $0.retryBackoffSeconds = [0] },
      against: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 0, max: 0, maxSteps: 2)))
  }
}

/// Settings are checked in the order of the settings table, with retry back-off last: the first refused is
/// the one reported.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func tunedValuesAreCheckedInAFixedOrderRetryBackOffLast() {
  var names = QueuePolicy.settings.map(\.wireName) + [QueuePolicy.retryBackoffWireName]
  #expect(
    names == [
      "offer_timeout_seconds", "maximum_claim_wait_seconds", "sweep_interval_seconds",
      "node_suspect_after_seconds", "node_lost_after_seconds", "runtime_grace_seconds", "queued_limit",
      "live_attempt_limit", "waiting_claims_per_node", "unstarted_offers_per_node",
      "abandoned_offers_before_exclusion", "retry_backoff_seconds",
    ])
  // Every setting out of bounds at first; each round fixes the one reported.
  var tuning = SchedulingSettings()
  for setting in QueuePolicy.settings { tuning[keyPath: setting.tuned] = 0 }
  tuning.retryBackoffSeconds = [0]
  while !names.isEmpty {
    #expect(throws: QueueRejection.tuningOutOfBounds(names[0])) {
      try tuning.check(against: everyBound, defaults: QueuePolicy())
    }
    let fixed = names.removeFirst()
    if let setting = QueuePolicy.settings.first(where: { $0.wireName == fixed }) {
      tuning[keyPath: setting.tuned] = nil
    } else {
      tuning.retryBackoffSeconds = nil
    }
  }
  #expect(throws: Never.self) { try tuning.check(against: everyBound, defaults: QueuePolicy()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSettingWithoutBoundsIsNotTunable() {
  #expect(throws: QueueRejection.settingNotTunable("queued_limit")) {
    try check({ $0.queuedLimit = 20 }, against: SchedulingBounds(offerTimeoutSeconds: wide))
  }
  #expect(throws: QueueRejection.settingNotTunable("retry_backoff_seconds")) {
    try check({ $0.retryBackoffSeconds = [] }, against: nil)
  }
  // Absent settings take their defaults, so an empty tuning is valid under any roster.
  #expect(throws: Never.self) { try check({ _ in }, against: nil) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func retryStepsAreRefusedBeyondTheBoundsSteps() {
  let bounds = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 10, max: 600, maxSteps: 2))
  #expect(throws: Never.self) { try check({ $0.retryBackoffSeconds = [10, 600] }, against: bounds) }
  #expect(throws: Never.self) { try check({ $0.retryBackoffSeconds = [] }, against: bounds) }
  #expect(throws: QueueRejection.tuningOutOfBounds("retry_backoff_seconds")) {
    try check({ $0.retryBackoffSeconds = [10, 20, 30] }, against: bounds)
  }
  #expect(throws: QueueRejection.tuningOutOfBounds("retry_backoff_seconds")) {
    try check({ $0.retryBackoffSeconds = [9] }, against: bounds)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningThatLeavesLostNotAfterSuspectIsRefused() {
  let reason = QueueRejection.invalidTuning(
    "node_lost_after_seconds must be greater than node_suspect_after_seconds")
  // Lost is absent, so it takes its default of 180.
  #expect(throws: reason) { try check { $0.nodeSuspectAfterSeconds = 200 } }
  #expect(throws: reason) {
    try check {
      $0.nodeSuspectAfterSeconds = 120
      $0.nodeLostAfterSeconds = 120
    }
  }
  #expect(throws: Never.self) {
    try check {
      $0.nodeSuspectAfterSeconds = 200
      $0.nodeLostAfterSeconds = 201
    }
  }
  // A tuning that sets neither leaves the pair to the bounds, whose fallback applies.
  #expect(throws: Never.self) {
    try check({ _ in }, against: SchedulingBounds(nodeLostAfterSeconds: TuningBound(min: 30, max: 50)))
  }
}
