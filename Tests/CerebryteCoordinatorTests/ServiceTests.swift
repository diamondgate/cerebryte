import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@testable import CerebryteCoordinator

/// A tuned sweep interval applies from the next wait: the service reads it before each one.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theSweepServiceReadsTheIntervalBeforeEachWait() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let queue = coordinator.queue
  let bounded = try fleet.successor(of: fleet.roster) { $0.scheduling = Fleet.schedulingBounds }
  coordinator.roster.replace(with: RosterHolder.Trust(roster: bounded, highestEpochSeen: 1))
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw CoordinatorTestError.notCreated
  }
  _ = try await queue.heartbeat(try fleet.heartbeat())
  guard case .offer = try await queue.claim(try fleet.claim()) else { throw CoordinatorTestError.unexpected }

  let sleeper = ManualSleepClock()
  let service = Task {
    await SweepService(queue: queue, sessions: nil, sleeper: sleeper, logger: Logger(label: "test")).run()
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func queueAlertsAreLoggedAsWarningsWithTheirDetails() throws {
  let captured = CapturedLog()
  let log = CoordinatorServer.alertLogger(Logger(label: "test") { _ in captured })
  log(
    .schedulingSettingChanged(
      reason: .boundsClamped, setting: "offer_timeout_seconds", from: "90", to: "45", rosterVersion: 3))
  log(.livenessThresholdsAtEngineDefaults(rosterVersion: 4))
  let entries = captured.all
  #expect(entries.map(\.0) == [.warning, .warning])
  #expect(
    entries.first?.2 == [
      "reason": "bounds_clamped", "setting": "offer_timeout_seconds", "old_value": "90", "new_value": "45",
      "roster_version": "3",
    ])
  #expect(entries.last?.2 == ["roster_version": "4"])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aMovedSettingsAlertNamesItsCause() throws {
  let captured = CapturedLog()
  let log = CoordinatorServer.alertLogger(Logger(label: "test") { _ in captured })
  let reasons: [SettingMoveReason] = [
    .boundsClamped, .boundsWidened, .tuningPinnedByRoster, .engineDefaultChanged,
  ]
  for reason in reasons {
    log(
      .schedulingSettingChanged(
        reason: reason, setting: "queued_limit", from: "20", to: "40", rosterVersion: 3))
  }
  #expect(
    captured.all.map(\.1) == [
      "a new roster's narrower scheduling bounds moved a setting in force",
      "a new roster's wider scheduling bounds let a setting in force move back toward its tuned value or default",
      "a new roster no longer bounds a scheduling setting, so it is back at its default",
      "a new engine default moved a scheduling setting in force",
    ])
}
