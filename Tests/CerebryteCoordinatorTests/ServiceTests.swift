import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@testable import CerebryteCoordinator

/// A tuned sweep interval applies from the next wait: the service reads it before each one.
@Test(.timeLimit(.minutes(1))) func theSweepServiceReadsTheIntervalBeforeEachWait() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let queue = coordinator.queue
  let bounded = try fleet.successor(of: fleet.roster) { $0.scheduling = Fleet.schedulingBounds }
  coordinator.roster.replace(with: RosterHolder.Trust(roster: bounded, highestEpochSeen: 1))
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw CoordinatorTestError.notCreated
  }
  _ = try await queue.heartbeat(try fleet.heartbeat())
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer = try await queue.claim(try fleet.claim()) else { throw CoordinatorTestError.unexpected }

  let sleeper = ManualSleepClock()
  let service = Task {
    await SweepService(
      queue: queue, sessions: nil,
      clock: testClock(coordinator.clockGuard),
      sleeper: sleeper, logger: Logger(label: "test")
    ).run()
  }
  defer { service.cancel() }
  try await eventually { sleeper.sleeperCount == 1 }
  var settings = SchedulingSettings()
  settings.sweepIntervalSeconds = 2
  _ = try await queue.tune(try fleet.tuning(settings))
  // The wait under way keeps the interval it began with.
  sleeper.advance(by: .seconds(5))
  try await eventually { sleeper.sleeperCount == 1 }
  // Past the offer's timeout, the next sweep, 2 s on, takes the offer back.
  fleet.clock.advance(by: 61)
  sleeper.advance(by: .seconds(2))
  try await eventually { try await queue.job(job.jobID, for: Fleet.laptop).state == .queued }
}

@Test(.timeLimit(.minutes(1))) func queueAlertsAreLoggedAsWarningsWithTheirDetails() throws {
  let captured = CapturedLog()
  let log = alertSink(Logger(label: "test") { _ in captured }).queueAlerts
  log(
    .schedulingSettingChanged(
      reason: .boundsClamped, setting: "offer_timeout_seconds", from: "90", to: "45", rosterVersion: 3))
  log(.livenessThresholdsAtEngineDefaults(rosterVersion: 4))
  let entries = captured.all
  #expect(entries.map(\.0) == [.warning, .warning])
  #expect(entries.map(\.1) == ["scheduling_setting_changed", "liveness_thresholds_at_engine_defaults"])
  #expect(
    entries.first?.2 == [
      "reason": "bounds_clamped", "setting": "offer_timeout_seconds", "old_value": "90", "new_value": "45",
      "roster_version": "3", "alert": "true",
    ])
  #expect(entries.last?.2 == ["roster_version": "4", "alert": "true"])
}

@Test(.timeLimit(.minutes(1))) func aMovedSettingsAlertNamesItsCause() throws {
  let captured = CapturedLog()
  let log = alertSink(Logger(label: "test") { _ in captured }).queueAlerts
  let reasons: [SettingMoveReason] = [
    .boundsClamped, .boundsWidened, .tuningPinnedByRoster, .engineDefaultChanged,
  ]
  for reason in reasons {
    log(
      .schedulingSettingChanged(
        reason: reason, setting: "queued_limit", from: "20", to: "40", rosterVersion: 3))
  }
  #expect(captured.all.map(\.1) == Array(repeating: "scheduling_setting_changed", count: 4))
  #expect(captured.all.compactMap { $0.2["reason"].map { "\($0)" } } == reasons.map(\.rawValue))
}
