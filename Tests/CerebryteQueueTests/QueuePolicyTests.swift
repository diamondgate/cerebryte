import CerebryteJobs
import Testing

@testable import CerebryteQueue

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDefaultsAreTheDecidedValuesAndWithinTheSafetyRanges() throws {
  let defaults = QueuePolicy()
  #expect(try QueuePolicy(QueuePolicy.Tuning()) == defaults)
  #expect(defaults.retryBackoff == [30, 120])
  #expect(defaults.offerTimeout == 60)
  #expect(defaults.maximumClaimWait == 25)
  #expect(defaults.sweepInterval == 5)
  #expect(defaults.nodeSuspectAfter == 60)
  #expect(defaults.nodeLostAfter == 180)
  #expect(defaults.queuedLimit == 20)
  #expect(defaults.liveAttemptLimit == 2)
  #expect(defaults.waitingClaimsPerNode == 1)
  #expect(defaults.unstartedOffersPerNode == 4)
  #expect(defaults.abandonedOffersBeforeExclusion == 3)
  #expect(defaults.runtimeGrace == 300)
}

private func tuned(_ change: (inout QueuePolicy.Tuning) -> Void) throws(QueuePolicyError) -> QueuePolicy {
  var tuning = QueuePolicy.Tuning()
  change(&tuning)
  return try QueuePolicy(tuning)
}

/// Each single-valued tunable, by its setting name.
private func keyPath(of setting: String) -> WritableKeyPath<QueuePolicy.Tuning, Int64>? {
  switch setting {
  case "waiting_claims_per_node": \.waitingClaimsPerNode
  case "unstarted_offers_per_node": \.unstartedOffersPerNode
  case "abandoned_offers_before_exclusion": \.abandonedOffersBeforeExclusion
  case "queued_limit": \.queuedLimit
  case "live_attempt_limit": \.liveAttemptLimit
  case "offer_timeout": \.offerTimeout
  case "maximum_claim_wait": \.maximumClaimWait
  case "sweep_interval": \.sweepInterval
  case "runtime_grace": \.runtimeGrace
  default: nil
  }
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    "waiting_claims_per_node", "unstarted_offers_per_node", "abandoned_offers_before_exclusion",
    "queued_limit",
    "live_attempt_limit", "offer_timeout", "maximum_claim_wait", "sweep_interval", "runtime_grace",
  ])
func everyTunableHasAHardSafetyRange(setting: String) throws {
  let tunable = try #require(keyPath(of: setting))
  let range = try #require(QueuePolicy.safetyRanges[setting])
  #expect(range.lowerBound >= 1)
  #expect(try tuned { $0[keyPath: tunable] = range.lowerBound }[dynamicMember: tunable] == range.lowerBound)
  #expect(try tuned { $0[keyPath: tunable] = range.upperBound }[dynamicMember: tunable] == range.upperBound)
  #expect(throws: QueuePolicyError.outOfRange(setting: setting, allowed: range)) {
    try tuned { $0[keyPath: tunable] = range.lowerBound - 1 }
  }
  #expect(throws: QueuePolicyError.outOfRange(setting: setting, allowed: range)) {
    try tuned { $0[keyPath: tunable] = range.upperBound + 1 }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func nodeLivenessThresholdsAreBoundedAndOrdered() throws {
  // A node is never suspect before missing a heartbeat, nor lost before missing three.
  let interval = JobObjects.heartbeatInterval
  #expect(interval == 15)
  #expect(QueuePolicy.safetyRanges["node_suspect_after"] == (2 * interval)...3_600)
  #expect(QueuePolicy.safetyRanges["node_lost_after"] == (4 * interval)...86_400)
  #expect(throws: QueuePolicyError.outOfRange(setting: "node_suspect_after", allowed: 30...3_600)) {
    try tuned { $0.nodeSuspectAfter = 29 }
  }
  #expect(throws: QueuePolicyError.outOfRange(setting: "node_lost_after", allowed: 60...86_400)) {
    try tuned {
      $0.nodeSuspectAfter = 30
      $0.nodeLostAfter = 59
    }
  }
  #expect(
    try tuned {
      $0.nodeSuspectAfter = 30; $0.nodeLostAfter = 60
    }.nodeLostAfter == 60)
  #expect(throws: QueuePolicyError.self) { try tuned { $0.nodeSuspectAfter = 0 } }
  #expect(throws: QueuePolicyError.self) { try tuned { $0.nodeLostAfter = 1_000_000 } }
  #expect(throws: QueuePolicyError.lostNotAfterSuspect) {
    try tuned {
      $0.nodeSuspectAfter = 120
      $0.nodeLostAfter = 120
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func retryBackoffStepsAreBounded() throws {
  #expect(try tuned { $0.retryBackoff = [] }.maximumInfrastructureRetries == 0)
  #expect(throws: QueuePolicyError.self) { try tuned { $0.retryBackoff = [0] } }
  #expect(throws: QueuePolicyError.self) { try tuned { $0.retryBackoff = [30, 86_401] } }
  #expect(throws: QueuePolicyError.self) { try tuned { $0.retryBackoff = Array(repeating: 30, count: 11) } }
}
