import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// Every alert of the coordinator goes through one sink (docs/operations.md, "Observability"): a warning whose message
// is the token, with `alert` `true`, counted once per raise.

/// An alert of the queue under each token, or nil for a token the queue does not raise. The switch has no default, so
/// a token added to `AlertLabel` is answered here, and a `QueueAlert` that gains a case needs a token to be logged
/// under (see `QueueAlert.token`), which then needs an answer here.
private func queueAlert(_ token: AlertLabel) -> QueueAlert? {
  switch token {
  case .startedWithoutAcknowledgment:
    .startedWithoutAcknowledgment(node: Fleet.mac, jobID: "ab", attempt: 1)
  case .schedulingSettingChanged:
    .schedulingSettingChanged(
      reason: .boundsClamped, setting: "queued_limit", from: "20", to: "40", rosterVersion: 3)
  case .livenessThresholdsAtEngineDefaults: .livenessThresholdsAtEngineDefaults(rosterVersion: 4)
  case .rosterCheckpointRefused: .rosterCheckpointRefused(reason: "malformed", source: .publish)
  case .rosterRefused: .rosterRefused(reason: "malformed", source: .publish, claimedVersion: nil)
  case .rosterForkDetected: .rosterForkDetected(version: 2, held: "aa", published: "bb")
  case .rosterStale: .rosterStale(ageSeconds: nil, boundSeconds: 300)
  case .relayAdmissionRefused: .relayAdmissionRefused(reason: "admission_mismatch", source: .publish)
  case .relayAdmissionStale: .relayAdmissionStale(rosterVersion: 2, heldExpiresAt: nil)
  case .nodeWithoutPrekey: .nodeWithoutPrekey(node: Fleet.mac, missingSeconds: 60)
  case .jobWithoutRecipient: .jobWithoutRecipient(jobID: "cd")
  case .sealingCheckFailed: .sealingCheckFailed(check: .dropPrekeys, reason: "store_unavailable")
  case .enrollmentWithoutToken: .enrollmentWithoutToken(tokenID: "ef", suppressed: 0)
  case .clockRefusalsRepeated: .clockRefusalsRepeated(node: Fleet.mac, jobID: "ab", refusals: 3)
  case .clockOffsetWarning: .clockOffsetWarning(node: Fleet.mac, figures: figures)
  case .clockOffsetRefused: .clockOffsetRefused(node: Fleet.mac, figures: figures)
  case .clockOffsetRefusedShare:
    .clockOffsetRefusedShare(refused: 3, measured: 4, medianOffsetMilliseconds: 7_200)
  case .clockUnmeasuredNodes: .clockUnmeasuredNodes(nodes: 2)
  case .nodeLivenessCredited:
    .nodeLivenessCredited(node: Fleet.mac, silentSeconds: 195, lostAfterSeconds: 180)
  case .coordinatorUnreachable, .attemptsFencedRepeatedly, .clockSkewSuspected, .identityKeyMismatch,
    .cancelRefused, .resultDeliveryUnconfirmed, .prekeyUnpublished, .prekeyChurn, .payloadUnsealFailed,
    .sessionFrameRejected, .sessionHandshakeRefusals, .sessionCapacityReached, .sessionSuiteBelowFloor,
    .identityRateLimited,
    .enrollmentResponseRefused, .clockBehind, .clockSteppedForward, .clockResetApplied, .tuiAuditWriteFailed,
    .listenerAddressLost, .gatewayNotServing, .modelCredentialRefused, .routedFramesRefused,
    .modelFleetBudgetReached, .modelFleetBudgetThreshold, .modelUnpricedModel, .modelLinkDown,
    .modelLinkSignInRefused, .modelLinkProtocolError:
    nil
  }
}

/// A reading 6 s ahead, bounded from below only.
private let figures = ClockOffsetFigures(
  ClockOffsetReading(lowestMicroseconds: 6_000_000, highestMicroseconds: nil), estimate: nil,
  limits: ClockOffsetLimitSettings.defaults.limits(vaultNode: false))

/// One alert of each kind the queue raises, in the order of the tokens.
private let everyQueueAlert: [QueueAlert] = AlertLabel.allCases.compactMap(queueAlert)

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

@Test(.timeLimit(.minutes(1))) func eachQueueAlertIsLoggedUnderTheTokenItWasListedBy() {
  for token in AlertLabel.allCases {
    if let alert = queueAlert(token) { #expect(alert.token == token) }
  }
  #expect(everyQueueAlert.count == 19)
}

/// The share alert says the coordinator's own clock may be the one wrong, and where to look, with the counts and the
/// nodes' median offset, `none` before any is read.
@Test(.timeLimit(.minutes(1)), arguments: [(7_200, "7200"), (nil, "none")] as [(Int64?, String)])
func theRefusedShareAlertPointsAtTheCoordinatorsOwnClock(median: Int64?, logged: String) {
  let log = CapturedLog()
  sink(log, registry()).queueAlerts(
    .clockOffsetRefusedShare(refused: 3, measured: 4, medianOffsetMilliseconds: median))
  let line = log.all.first
  #expect(line?.1 == "clock_offset_refused_share")
  #expect(
    line?.2.mapValues { "\($0)" } == [
      "alert": "true", "refused": "3", "measured": "4", "median_offset_milliseconds": "\(logged)",
      "fix":
        "most measured nodes are refused at once, so the coordinator's own clock may be the one wrong: check it "
        + "against a trusted time source first (docs/operations.md, \"Clock offset limits\", step 3)",
    ])
}

@Test(.timeLimit(.minutes(1))) func eachQueueAlertIsLoggedUnderItsTokenWithAlertTrue() {
  let log = CapturedLog()
  let alerts = sink(log, registry())
  for alert in everyQueueAlert { alerts.queueAlerts(alert) }
  #expect(log.all.map(\.0) == Array(repeating: Logger.Level.warning, count: everyQueueAlert.count))
  #expect(log.all.map(\.1) == AlertLabel.allCases.filter { queueAlert($0) != nil }.map(\.rawValue))
  #expect(log.all.allSatisfy { $0.2["alert"] == "true" })
}

@Test(.timeLimit(.minutes(1))) func eachRaiseIsCountedOnceUnderItsToken() {
  let metrics = registry()
  let alerts = sink(CapturedLog(), metrics)
  for alert in everyQueueAlert { alerts.queueAlerts(alert) }
  alerts.raise(.sessionCapacityReached)
  alerts.raise(.sessionCapacityReached)
  let counted = metrics.series(MetricCatalog.alertsTotal)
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
    metrics.series(MetricCatalog.alertLastRaisedTimestampSeconds) == [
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
  for token in [
    AlertLabel.startedWithoutAcknowledgment, .schedulingSettingChanged, .livenessThresholdsAtEngineDefaults,
  ] {
    if let alert = queueAlert(token) { alerts.queueAlerts(alert) }
  }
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

@Test(.timeLimit(.minutes(1))) func theUnmeasuredAlertCarriesItsCountAndWhatToDo() {
  let log = CapturedLog()
  sink(log, registry()).queueAlerts(.clockUnmeasuredNodes(nodes: 2))
  #expect(log.all.first?.1 == "clock_unmeasured_nodes")
  #expect(
    log.all.first?.2.mapValues { "\($0)" } == [
      "alert": "true", "nodes": "2",
      "fix": "these nodes get no work: find each in the node_clock_unmeasured lines (docs/operations.md, "
        + "\"Clock offset limits\")",
    ])
}

@Test(.timeLimit(.minutes(1))) func theUnmeasuredNoticesAreLoggedUnderTheirTokens() {
  let log = CapturedLog()
  let notices = CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })
  notices(.nodeClockUnmeasured(node: Fleet.mac, unmeasuredSeconds: 75, afterSeconds: 60))
  notices(.clockUnmeasuredNodesCleared)
  #expect(log.all.map(\.1) == ["node_clock_unmeasured", "clock_unmeasured_nodes_cleared"])
  #expect(log.all.map(\.0) == [.warning, .info])
  #expect(
    log.all.first?.2.mapValues { "\($0)" } == [
      "node_id": "\(Fleet.mac)", "unmeasured_seconds": "75", "after_seconds": "60",
    ])
}

// An alert's line names, as its source, the module of the code that raised it, as a line logged there itself would
// (docs/operations.md, "Observability"): the sink's own module only for what that module raises.

@Test(.timeLimit(.minutes(1))) func anAlertTheCoordinatorRaisesNamesTheCoordinatorAsItsSource() {
  let log = CapturedLog()
  sink(log, registry()).queueAlerts(.jobWithoutRecipient(jobID: "cd"))
  #expect(log.all.map(\.1) == ["job_without_recipient"])
  #expect(log.sources == ["CerebryteCoordinator"])
}

@Test(.timeLimit(.minutes(1))) func anAlertTheSessionServerRaisesNamesTheSessionServerAsItsSource() {
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.requestsPerMinute = 60
  let limits = RateLimits(
    settings: settings, elapsed: { .zero }, metrics: registry(), alerts: sink(log, registry()),
    logger: Logger(label: "test") { _ in log })
  // A minute's worth is spent at once; the next is refused, logged and raised.
  for _ in 0..<60 { #expect(limits.charge(.request, to: Fleet.mac) == nil) }
  #expect(limits.charge(.request, to: Fleet.mac) != nil)
  #expect(log.all.map(\.1) == ["rate_limited", "identity_rate_limited"])
  #expect(log.sources == ["CerebryteSessionServer", "CerebryteSessionServer"])
}

@Test(.timeLimit(.minutes(1))) func anAlertRaisedHereNamesThisModuleAsALineLoggedHereDoes() {
  let log = CapturedLog()
  sink(log, registry()).raise(.rosterStale)
  Logger(label: "test") { _ in log }.warning("logged_here")
  #expect(log.sources == ["CerebryteCoordinatorTests", "CerebryteCoordinatorTests"])
}

/// The sink reads a file's module as swift-log does, a raw identifier's backticks kept.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("CerebryteCoordinator/AlertLog.swift", "CerebryteCoordinator"),
    ("`My Module`/A/B.swift", "`My Module`"), ("`unclosed/A.swift", "n/a"), ("NoSlash.swift", "n/a"),
  ])
func theSourceIsTheModuleBeforeTheFirstSlash(fileID: String, module: String) {
  #expect(AlertSink.module(of: fileID) == module)
}
