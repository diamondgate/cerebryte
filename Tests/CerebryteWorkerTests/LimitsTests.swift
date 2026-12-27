import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteSessionClient
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@testable import CerebryteWorker

/// The safety limits are configurable within bounds that keep each one a limit.
@Test(.timeLimit(.minutes(1))) func safetyLimitsDefaultToTheirCompiledValues() throws {
  let standard = WorkerLimits.standard
  #expect(standard.answeredResultRetentionSeconds == 86_400)
  #expect(standard.retryAfterCeilingSeconds == 300)
  #expect(standard.claimWaitMinimumSeconds == 1)
  #expect(standard.claimWaitMaximumSeconds == 25)
  #expect(standard.clockSkewBackoffFloorSeconds == 60)
  #expect(standard.clockSkewBackoffCapSeconds == 900)
  #expect(standard.unknownPrekeyReplacementIntervalSeconds == 900)
  #expect(standard.staleRosterSessionMaximumAgeSeconds == 43_200)
  #expect(standard.sessionReopenMarginSeconds == 30)
  #expect(standard.sessionCloseRetries == 2)
  #expect(try WorkerLimits() == standard)
}

/// The margin the command-line client and the TUI take by default too, from 5 to 300 seconds.
@Test(.timeLimit(.minutes(1))) func theSessionReopenMarginIsHeldToItsRange() {
  let range = WorkerLimits.sessionReopenMarginRange
  #expect(range == 5...300)
  #expect(WorkerLimits.standard.sessionReopenMarginSeconds == SessionClient.defaultReopenMarginSeconds)
  for value in [range.lowerBound, range.upperBound] {
    #expect((try? WorkerLimits(sessionReopenMarginSeconds: value))?.sessionReopenMarginSeconds == value)
  }
  for value in [0, -1, range.lowerBound - 1, range.upperBound + 1] {
    #expect(throws: WorkerLimitError(name: "session_reopen_margin_seconds", value: value, allowed: range)) {
      try WorkerLimits(sessionReopenMarginSeconds: value)
    }
  }
}

/// The close retries the command-line client and the TUI take by default too, from 0 to 5.
@Test(.timeLimit(.minutes(1))) func theSessionCloseRetriesAreHeldToTheirRange() {
  let range = WorkerLimits.sessionCloseRetriesRange
  #expect(range == 0...5)
  #expect(WorkerLimits.standard.sessionCloseRetries == SessionClient.defaultCloseRetries)
  for value in [range.lowerBound, range.upperBound] {
    #expect((try? WorkerLimits(sessionCloseRetries: value))?.sessionCloseRetries == value)
  }
  for value in [-1, range.upperBound + 1] {
    #expect(throws: WorkerLimitError(name: "session_close_retries", value: value, allowed: range)) {
      try WorkerLimits(sessionCloseRetries: value)
    }
  }
}

/// The coordinator's range for its own maximum session age, so the worker's is never the longer by default.
@Test(.timeLimit(.minutes(1))) func theStaleRosterSessionMaximumAgeIsHeldToItsRange() {
  let range = WorkerLimits.staleRosterSessionMaximumAgeRange
  #expect(range == 300...43_200)
  for value in [range.lowerBound, range.upperBound] {
    #expect(
      (try? WorkerLimits(staleRosterSessionMaximumAgeSeconds: value))?.staleRosterSessionMaximumAgeSeconds
        == value)
  }
  for value in [0, -1, range.lowerBound - 1, range.upperBound + 1] {
    #expect(
      throws: WorkerLimitError(name: "stale_roster_session_maximum_age_seconds", value: value, allowed: range)
    ) { try WorkerLimits(staleRosterSessionMaximumAgeSeconds: value) }
  }
}

@Test(.timeLimit(.minutes(1))) func theUnknownPrekeyReplacementIntervalIsHeldToItsRange() {
  let range = WorkerLimits.unknownPrekeyReplacementIntervalRange
  #expect(range == 60...86_400)
  for value in [range.lowerBound, range.upperBound] {
    #expect(
      (try? WorkerLimits(unknownPrekeyReplacementIntervalSeconds: value))?
        .unknownPrekeyReplacementIntervalSeconds == value)
  }
  for value in [0, -1, range.lowerBound - 1, range.upperBound + 1] {
    #expect(
      throws: WorkerLimitError(
        name: "unknown_prekey_replacement_interval_seconds", value: value, allowed: range)
    ) { try WorkerLimits(unknownPrekeyReplacementIntervalSeconds: value) }
  }
}

@Test(.timeLimit(.minutes(1))) func safetyLimitsAcceptBothEdgesOfTheirRanges() throws {
  for value: Int64 in [3_600, 2_592_000] {
    #expect(try WorkerLimits(answeredResultRetentionSeconds: value).answeredResultRetentionSeconds == value)
  }
  for value: Int64 in [30, 3_600] {
    #expect(try WorkerLimits(retryAfterCeilingSeconds: value).retryAfterCeilingSeconds == value)
  }
  for value: Int64 in [1, 10] {
    #expect(try WorkerLimits(claimWaitMinimumSeconds: value).claimWaitMinimumSeconds == value)
  }
  for value: Int64 in [10, 55] {
    #expect(try WorkerLimits(claimWaitMaximumSeconds: value).claimWaitMaximumSeconds == value)
  }
  for value: Int64 in [10, 300] {
    #expect(try WorkerLimits(clockSkewBackoffFloorSeconds: value).clockSkewBackoffFloorSeconds == value)
  }
  for value: Int64 in [60, 3_600] {
    #expect(try WorkerLimits(clockSkewBackoffCapSeconds: value).clockSkewBackoffCapSeconds == value)
  }
  // Where the ranges meet, a minimum equal to its maximum.
  let equalWaits = try WorkerLimits(claimWaitMinimumSeconds: 10, claimWaitMaximumSeconds: 10)
  #expect(equalWaits.claimWaitBounds == 10...10)
  let equalBackoff = try WorkerLimits(clockSkewBackoffFloorSeconds: 60, clockSkewBackoffCapSeconds: 60)
  #expect(equalBackoff.clockSkewBackoffFloorSeconds == equalBackoff.clockSkewBackoffCapSeconds)
}

@Test(.timeLimit(.minutes(1))) func safetyLimitsOutsideTheirRangesAreRefusedByName() {
  for value: Int64 in [0, -1, 3_599, 2_592_001] {
    #expect(
      throws: WorkerLimitError(
        name: "answered_result_retention_seconds", value: value, allowed: 3_600...2_592_000)
    ) { try WorkerLimits(answeredResultRetentionSeconds: value) }
  }
  for value: Int64 in [0, 29, 3_601] {
    #expect(throws: WorkerLimitError(name: "retry_after_ceiling_seconds", value: value, allowed: 30...3_600))
    {
      try WorkerLimits(retryAfterCeilingSeconds: value)
    }
  }
  for value: Int64 in [0, -1, 11] {
    #expect(throws: WorkerLimitError(name: "claim_wait_minimum_seconds", value: value, allowed: 1...10)) {
      try WorkerLimits(claimWaitMinimumSeconds: value)
    }
  }
  for value: Int64 in [9, 56, 120] {
    #expect(throws: WorkerLimitError(name: "claim_wait_maximum_seconds", value: value, allowed: 10...55)) {
      try WorkerLimits(claimWaitMaximumSeconds: value)
    }
  }
  for value: Int64 in [0, 9, 301] {
    #expect(
      throws: WorkerLimitError(name: "clock_skew_backoff_floor_seconds", value: value, allowed: 10...300)
    ) { try WorkerLimits(clockSkewBackoffFloorSeconds: value) }
  }
  for value: Int64 in [59, 3_601] {
    #expect(
      throws: WorkerLimitError(name: "clock_skew_backoff_cap_seconds", value: value, allowed: 60...3_600)
    ) { try WorkerLimits(clockSkewBackoffCapSeconds: value) }
  }
  // A cap below the floor's whole range is refused as the cap.
  #expect(throws: WorkerLimitError(name: "clock_skew_backoff_cap_seconds", value: 5, allowed: 60...3_600)) {
    try WorkerLimits(clockSkewBackoffCapSeconds: 5)
  }
}

/// The clock-skew floor is no higher than its cap: the floor is refused, with the range the cap leaves it.
@Test(.timeLimit(.minutes(1))) func theClockSkewFloorIsNoHigherThanItsCap() {
  #expect(
    throws: WorkerLimitError(name: "clock_skew_backoff_floor_seconds", value: 61, allowed: 10...60)
  ) { try WorkerLimits(clockSkewBackoffFloorSeconds: 61, clockSkewBackoffCapSeconds: 60) }
  #expect(
    throws: WorkerLimitError(name: "clock_skew_backoff_floor_seconds", value: 300, allowed: 10...120)
  ) { try WorkerLimits(clockSkewBackoffFloorSeconds: 300, clockSkewBackoffCapSeconds: 120) }
}

/// A `Retry-After` is honored up to the configured ceiling, however long the coordinator asks for.
@Test(
  .timeLimit(.minutes(1)), arguments: [WorkerLimits.standard, try WorkerLimits(retryAfterCeilingSeconds: 30)])
func aRetryAfterIsHonoredUpToItsCeiling(limits: WorkerLimits) async throws {
  let setup = try EngineSetup(limits: limits)
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let claim = Task { try await engine.claim() }
  try await setup.transport.next().answer(
    .refused(CoordinatorProblem(status: 503, reason: "store_unavailable", retryAfterSeconds: 86_400)))
  try await setup.advanceSleeper(by: .seconds(limits.retryAfterCeilingSeconds - 1))
  #expect(!setup.transport.hasPending)
  setup.clock.advance(by: .seconds(1))
  try await setup.transport.next().answer(.noOffer)
  #expect(try await value(of: claim) == .noOffer)
}

/// The coordinator's maximum claim wait is held to the configured bounds.
@Test(.timeLimit(.minutes(1))) func theClaimWaitIsHeldToTheConfiguredBounds() async throws {
  let setup = try EngineSetup(
    limits: try WorkerLimits(claimWaitMinimumSeconds: 5, claimWaitMaximumSeconds: 10))
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  for (maximum, wait) in [(Int64(60), Int64(10)), (0, 5), (7, 7)] {
    try await setup.heartbeatRound(engine, reply: try setup.reply(maximumClaimWaitSeconds: maximum))
    let claim = Task { try await engine.claim() }
    let request = try await setup.transport.next()
    #expect(try request.body(ClaimBody.self).waitSeconds == wait)
    request.answer(.noOffer)
    #expect(try await value(of: claim) == .noOffer)
  }
}

/// The configured maximum is the only ceiling: a claim asks for as long as both it and the coordinator allow.
@Test(.timeLimit(.minutes(1))) func theConfiguredMaximumIsTheClaimWaitCeiling() async throws {
  let setup = try EngineSetup(limits: try WorkerLimits(claimWaitMaximumSeconds: 55))
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  for (maximum, wait) in [(Int64(60), Int64(55)), (55, 55), (40, 40)] {
    try await setup.heartbeatRound(engine, reply: try setup.reply(maximumClaimWaitSeconds: maximum))
    let claim = Task { try await engine.claim() }
    let request = try await setup.transport.next()
    #expect(try request.body(ClaimBody.self).waitSeconds == wait)
    request.answer(.noOffer)
    #expect(try await value(of: claim) == .noOffer)
  }
}

/// A result refused for its time is sent again after the configured clock-skew back-off: from the floor,
/// doubling.
@Test(.timeLimit(.minutes(1))) func aResultRefusedForItsTimeWaitsTheConfiguredBackOff() async throws {
  let setup = try EngineSetup(
    limits: try WorkerLimits(clockSkewBackoffFloorSeconds: 10, clockSkewBackoffCapSeconds: 60))
  let engine = try await setup.readyEngine()
  _ = try await setup.refusedOffer(on: engine)
  // Floor 10 s, then 10 s plus half of the next 10 s.
  for wait: Int64 in [10, 15] {
    try await setup.nextResult().answer(.refused(CoordinatorProblem(status: 400, reason: "expired")))
    try await setup.advanceSleeper(by: .seconds(wait - 1))
    #expect(!setup.transport.hasPending)
    setup.clock.advance(by: .seconds(1))
  }
  try await setup.nextResult().answer(.accepted)
}

/// A worker started with a limit or alert threshold other than its default warns once for each, so the change is
/// seen in its log.
@Test(.timeLimit(.minutes(1))) func settingsChangedFromTheirDefaultsAreWarnedOfAtStart() async throws {
  let setup = try EngineSetup(
    alertThresholds: try WorkerAlertThresholds(fencedAttemptsCount: 5),
    limits: try WorkerLimits(retryAfterCeilingSeconds: 60, clockSkewBackoffFloorSeconds: 10))
  let warnings = try await startupLog(of: setup).filter { $0.message == "worker_setting_changed" }
  #expect(warnings.map(\.level) == [.warning, .warning, .warning])
  #expect(
    warnings.map(\.metadata) == [
      ["setting": "fenced_attempts_count", "value": "5", "default": "3"],
      ["setting": "retry_after_ceiling_seconds", "value": "60", "default": "300"],
      ["setting": "clock_skew_backoff_floor_seconds", "value": "10", "default": "60"],
    ])
}

/// Every setting is named in the warning; none is warned of while it has its default, even when given explicitly.
@Test(.timeLimit(.minutes(1))) func everySettingIsWarnedOfOnlyWhenChanged() async throws {
  let defaults = try EngineSetup(
    alertThresholds: try WorkerAlertThresholds(coordinatorUnreachableAfterSeconds: 60),
    limits: try WorkerLimits(answeredResultRetentionSeconds: 86_400))
  #expect(try await startupLog(of: defaults).filter { $0.message == "worker_setting_changed" }.isEmpty)

  let changed = try EngineSetup(
    alertThresholds: try WorkerAlertThresholds(
      coordinatorUnreachableAfterSeconds: 120, fencedAttemptsCount: 4, fencedAttemptsWindowSeconds: 600,
      cancelRefusedAlertIntervalSeconds: 600, prekeyUnpublishedAfterSeconds: 600,
      prekeyChurnAlertIntervalSeconds: 1_200),
    limits: try WorkerLimits(
      answeredResultRetentionSeconds: 3_600, retryAfterCeilingSeconds: 30, claimWaitMinimumSeconds: 2,
      claimWaitMaximumSeconds: 40, clockSkewBackoffFloorSeconds: 30, clockSkewBackoffCapSeconds: 600,
      unknownPrekeyReplacementIntervalSeconds: 1_800))
  let warned = try await startupLog(of: changed).filter { $0.message == "worker_setting_changed" }
  #expect(
    warned.map { $0.metadata["setting"] } == [
      "coordinator_unreachable_after_seconds", "fenced_attempts_count", "fenced_attempts_window_seconds",
      "cancel_refused_alert_interval_seconds", "prekey_unpublished_after_seconds",
      "prekey_churn_alert_interval_seconds", "answered_result_retention_seconds",
      "retry_after_ceiling_seconds",
      "claim_wait_minimum_seconds", "claim_wait_maximum_seconds", "clock_skew_backoff_floor_seconds",
      "clock_skew_backoff_cap_seconds", "unknown_prekey_replacement_interval_seconds",
    ])
}

/// What the worker logs from starting until its first heartbeat is sent.
private func startupLog(of setup: EngineSetup) async throws -> [(
  level: Logger.Level, message: String, metadata: Logger.Metadata
)] {
  let engine = try setup.engine()
  let running = Task { try? await engine.run() }
  let heartbeat = try await setup.transport.nextHeartbeat()
  let log = setup.log.all
  running.cancel()
  heartbeat.answer(.unreachable)
  try await value(of: Task { await running.value })
  return log
}
