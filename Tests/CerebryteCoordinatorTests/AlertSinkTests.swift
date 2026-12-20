import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@testable import CerebryteCoordinator

// Every alert of the coordinator goes through one sink (docs/operations.md, "Observability"): a warning whose message
// is the token, with `alert` `true`, counted once per raise.

/// One alert of each kind the queue raises.
private let everyQueueAlert: [QueueAlert] = [
  .startedWithoutAcknowledgement(node: Fleet.mac, jobID: "ab", attempt: 1),
  .schedulingSettingChanged(
    reason: .boundsClamped, setting: "queued_limit", from: "20", to: "40", rosterVersion: 3),
  .livenessThresholdsAtEngineDefaults(rosterVersion: 4),
  .rosterCheckpointRefused(reason: "malformed", source: .publish),
  .rosterRefused(reason: "malformed", source: .publish, claimedVersion: nil),
  .rosterForkDetected(version: 2, held: "aa", published: "bb"),
  .rosterStale(ageSeconds: nil, boundSeconds: 300),
  .nodeWithoutPrekey(node: Fleet.mac, missingSeconds: 60),
  .jobWithoutRecipient(jobID: "cd"),
  .sealingCheckFailed(check: .dropPrekeys, reason: "store_unavailable"),
  .enrollmentWithoutToken(tokenID: "ef", suppressed: 0),
]

private func sink(_ log: CapturedLog, _ metrics: MetricRegistry, at time: TimeInterval = 1_000) -> AlertSink {
  AlertSink(
    metrics: metrics, clock: FixedWallClock(time), logger: Logger(label: "test") { _ in log })
}

private struct FixedWallClock: WallClock {
  let time: TimeInterval
  init(_ time: TimeInterval) { self.time = time }
  func now() -> Date { Date(timeIntervalSince1970: time) }
}

private func registry() -> MetricRegistry { MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0) }

@Test(.timeLimit(.minutes(1))) func eachQueueAlertIsLoggedUnderItsTokenWithAlertTrue() {
  let log = CapturedLog()
  let alerts = sink(log, registry())
  for alert in everyQueueAlert { alerts.queueAlerts(alert) }
  #expect(log.all.map(\.0) == Array(repeating: Logger.Level.warning, count: everyQueueAlert.count))
  #expect(
    log.all.map(\.1) == [
      "started_without_acknowledgement", "scheduling_setting_changed",
      "liveness_thresholds_at_engine_defaults",
      "roster_checkpoint_refused", "roster_refused", "roster_fork_detected", "roster_stale",
      "node_without_prekey",
      "job_without_recipient", "sealing_check_failed", "enrollment_without_token",
    ])
  #expect(log.all.allSatisfy { $0.2["alert"] == "true" })
}

@Test(.timeLimit(.minutes(1))) func eachRaiseIsCountedOnceUnderItsToken() {
  let metrics = registry()
  let alerts = sink(CapturedLog(), metrics)
  for alert in everyQueueAlert { alerts.queueAlerts(alert) }
  alerts.raise(.sessionCapacityReached)
  alerts.raise(.sessionCapacityReached)
  let counted = metrics.series(MetricCatalogue.alertsTotal)
  #expect(counted.count == everyQueueAlert.count + 1)
  #expect(counted[["alert": "session_capacity_reached"]] == 2)
  #expect(counted[["alert": "node_without_prekey"]] == 1)
  #expect(counted.filter { $0.key["alert"] != "session_capacity_reached" }.values.allSatisfy { $0 == 1 })
}

@Test(.timeLimit(.minutes(1))) func theLastRaisedTimeIsKeptPerToken() {
  let metrics = registry()
  let log = CapturedLog()
  sink(log, metrics, at: 1_000).raise(.rosterStale)
  sink(log, metrics, at: 1_500).raise(.rosterStale)
  sink(log, metrics, at: 1_200).raise(.jobWithoutRecipient)
  #expect(
    metrics.series(MetricCatalogue.alertLastRaisedTimestampSeconds) == [
      ["alert": "roster_stale"]: 1_500, ["alert": "job_without_recipient"]: 1_200,
    ])
}

@Test(.timeLimit(.minutes(1))) func anAlertsDetailsAreKeptAndAlertIsNotTakenFromThem() {
  let log = CapturedLog()
  sink(log, registry()).raise(.enrollmentResponseRefused, ["request_id": "r1", "alert": "false"])
  #expect(log.all.count == 1)
  #expect(log.all.first?.1 == "enrollment_response_refused")
  #expect(log.all.first?.2["request_id"] == "r1")
  #expect(log.all.first?.2["alert"] == "true")
}

@Test(.timeLimit(.minutes(1))) func theThreeSettingAlertsKeepTheirDetails() {
  let log = CapturedLog()
  let alerts = sink(log, registry())
  alerts.queueAlerts(everyQueueAlert[0])
  alerts.queueAlerts(everyQueueAlert[1])
  alerts.queueAlerts(everyQueueAlert[2])
  #expect(
    log.all.map(\.2) == [
      ["node_id": "\(Fleet.mac)", "job_id": "ab", "attempt": "1", "alert": "true"],
      [
        "reason": "bounds_clamped", "setting": "queued_limit", "old_value": "20", "new_value": "40",
        "roster_version": "3", "alert": "true",
      ],
      ["roster_version": "4", "alert": "true"],
    ])
}
