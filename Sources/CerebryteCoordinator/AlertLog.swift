import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import Logging

/// Where every alert of the process goes, until the alert webhook exists: logged as a warning whose message is
/// the alert's stable token, with `alert` `true` among its metadata so alert rules tell it from the line logged for
/// every occurrence, and counted in `alerts_total` and `alert_last_raised_timestamp_seconds`. Built once, at
/// composition, and handed to everything that raises one.
public struct AlertSink: Sendable {
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger

  public init(metrics: MetricRegistry, clock: any WallClock, logger: Logger) {
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
  }

  public func raise(_ alert: AlertLabel, _ details: Logger.Metadata = [:]) {
    metrics.increment(MetricCatalog.alertsTotal, labels: [LabelValue(alert)])
    metrics.set(
      MetricCatalog.alertLastRaisedTimestampSeconds, to: clock.now().timeIntervalSince1970,
      labels: [LabelValue(alert)])
    var metadata = details
    metadata["alert"] = "true"
    logger.warning("\(alert.rawValue)", metadata: metadata)
  }

  /// What the queue raises its alerts through.
  public var queueAlerts: @Sendable (QueueAlert) -> Void {
    { alert in raise(alert.token, alert.metadata) }
  }
}

extension CoordinatorServer {
  /// Logs each queue notice at info, under its token.
  public static func noticeLogger(
    _ logger: Logger = Logger(label: "cerebryte-coordinator")
  ) -> @Sendable (QueueNotice) -> Void {
    { notice in
      switch notice {
      case .prekeyDropped(let node, let prekeyID, let reason):
        logger.info(
          "prekey_dropped",
          metadata: [
            "node_id": "\(node)", "prekey_id": "\(prekeyID.lowercased)", "reason": "\(reason.rawValue)",
          ])
      case .metricsRefreshFailed(let reason):
        logger.warning("metrics_refresh_failed", metadata: ["reason": "\(reason)"])
      case .metricsReportRefused(let node, let reason):
        logger.info("metrics_report_refused", metadata: ["node_id": "\(node)", "reason": "\(reason)"])
      case .clockStandingChanged(let node, let from, let to, let figures):
        logger.info(
          "node_clock_standing_changed",
          metadata: ["node_id": "\(node)", "from": "\(from.rawValue)", "to": "\(to.rawValue)"]
            .merging(figures.metadata) { first, _ in first })
      case .clockOffsetOffersKept(let node, let reason):
        logger.warning("clock_offset_offers_kept", metadata: ["node_id": "\(node)", "reason": "\(reason)"])
      case .heartbeatCredited(let node, let issuedAt, let lastTaken, let highWater):
        logger.info(
          "node_heartbeat_credited",
          metadata: [
            "node_id": "\(node)", "basis": "\(HeartbeatCreditBasis.mark.rawValue)",
            "issued_at": "\(issuedAt)", "last_heartbeat_issued_at": "\(lastTaken)",
            "high_water": "\(highWater)",
          ])
      case .heartbeatCreditedInSession(let node, let issuedAt, let reason):
        logger.info(
          "node_heartbeat_credited",
          metadata: [
            "node_id": "\(node)", "basis": "\(HeartbeatCreditBasis.session.rawValue)",
            "issued_at": "\(issuedAt)", "reason": "\(reason)",
          ])
      case .heartbeatCreditFailed(let node, let reason):
        logger.warning("heartbeat_credit_failed", metadata: ["node_id": "\(node)", "reason": "\(reason)"])
      case .nodeLivenessCreditedCleared(let node, let reason):
        logger.info(
          "node_liveness_credited_cleared", metadata: ["node_id": "\(node)", "reason": "\(reason.rawValue)"])
      case .storeError(let kind, let code, let message, let suppressed):
        var metadata: Logger.Metadata = [
          "kind": "\(kind)", "message": "\(message)", "suppressed": "\(suppressed)",
        ]
        metadata["code"] = code.map { "\($0)" }
        logger.warning("store_error", metadata: metadata)
      case .clockOffsetRefusedShareCleared(let refused, let measured):
        logger.info(
          "clock_offset_refused_share_cleared",
          metadata: ["refused": "\(refused)", "measured": "\(measured)"])
      case .nodeClockUnmeasured(let node, let unmeasured, let after):
        logger.warning(
          "node_clock_unmeasured",
          metadata: [
            "node_id": "\(node)", "unmeasured_seconds": "\(unmeasured)", "after_seconds": "\(after)",
          ])
      case .clockUnmeasuredNodesCleared:
        logger.info("clock_unmeasured_nodes_cleared")
      }
    }
  }
}

extension QueueAlert {
  var token: AlertLabel {
    switch self {
    case .startedWithoutAcknowledgment: .startedWithoutAcknowledgment
    case .schedulingSettingChanged: .schedulingSettingChanged
    case .livenessThresholdsAtEngineDefaults: .livenessThresholdsAtEngineDefaults
    case .rosterCheckpointRefused: .rosterCheckpointRefused
    case .rosterRefused: .rosterRefused
    case .rosterForkDetected: .rosterForkDetected
    case .rosterStale: .rosterStale
    case .relayAdmissionRefused: .relayAdmissionRefused
    case .relayAdmissionStale: .relayAdmissionStale
    case .nodeWithoutPrekey: .nodeWithoutPrekey
    case .jobWithoutRecipient: .jobWithoutRecipient
    case .sealingCheckFailed: .sealingCheckFailed
    case .enrollmentWithoutToken: .enrollmentWithoutToken
    case .clockRefusalsRepeated: .clockRefusalsRepeated
    case .clockOffsetWarning: .clockOffsetWarning
    case .clockOffsetRefused: .clockOffsetRefused
    case .clockOffsetRefusedShare: .clockOffsetRefusedShare
    case .clockUnmeasuredNodes: .clockUnmeasuredNodes
    case .nodeLivenessCredited: .nodeLivenessCredited
    }
  }

  fileprivate var metadata: Logger.Metadata {
    switch self {
    case .startedWithoutAcknowledgment(let node, let jobID, let attempt):
      ["node_id": "\(node)", "job_id": "\(jobID)", "attempt": "\(attempt)"]
    case .schedulingSettingChanged(let reason, let setting, let from, let to, let rosterVersion):
      [
        "reason": "\(reason.rawValue)", "setting": "\(setting)", "old_value": "\(from)", "new_value": "\(to)",
        "roster_version": "\(rosterVersion)",
      ]
    case .livenessThresholdsAtEngineDefaults(let rosterVersion):
      ["roster_version": "\(rosterVersion)"]
    case .rosterCheckpointRefused(let reason, let source):
      ["reason": "\(reason)", "source": "\(source.rawValue)"]
    case .rosterRefused(let reason, let source, let claimedVersion):
      [
        "reason": "\(reason)", "source": "\(source.rawValue)",
        "claimed_version": "\(claimedVersion.map(String.init) ?? "none")",
      ]
    case .rosterForkDetected(let version, let held, let published):
      ["version": "\(version)", "held_hash": "\(held)", "published_hash": "\(published)"]
    case .rosterStale(let age, let bound):
      ["age_seconds": "\(age.map(String.init) ?? "none")", "bound_seconds": "\(bound)"]
    case .relayAdmissionRefused(let reason, let source):
      ["reason": "\(reason)", "source": "\(source.rawValue)"]
    case .relayAdmissionStale(let rosterVersion, let heldExpiresAt):
      [
        "roster_version": "\(rosterVersion)",
        "held_expires_at": "\(heldExpiresAt.map(String.init) ?? "none")",
      ]
    case .nodeWithoutPrekey(let node, let missing):
      ["node_id": "\(node)", "missing_seconds": "\(missing)"]
    case .jobWithoutRecipient(let jobID):
      ["job_id": "\(jobID)"]
    case .sealingCheckFailed(let check, let reason):
      ["check": "\(check.rawValue)", "reason": "\(reason)"]
    case .enrollmentWithoutToken(let tokenID, let suppressed):
      ["token_id": "\(tokenID)", "suppressed": "\(suppressed)"]
    case .clockRefusalsRepeated(let node, let jobID, let refusals):
      ["node_id": "\(node)", "job_id": "\(jobID)", "refusals": "\(refusals)"]
    case .clockOffsetWarning(let node, let figures), .clockOffsetRefused(let node, let figures):
      figures.metadata.merging(["node_id": "\(node)"]) { first, _ in first }
    case .clockOffsetRefusedShare(let refused, let measured, let median):
      [
        "refused": "\(refused)", "measured": "\(measured)",
        "median_offset_milliseconds": "\(median.map(String.init) ?? "none")",
        "fix": .string(Self.refusedShareFix),
      ]
    case .clockUnmeasuredNodes(let nodes):
      ["nodes": "\(nodes)", "fix": .string(Self.unmeasuredFix)]
    case .nodeLivenessCredited(let node, let silent, let lostAfter):
      [
        "node_id": "\(node)", "silent_seconds": "\(silent)", "lost_after_seconds": "\(lostAfter)",
        "fix": .string(Self.livenessCreditedFix),
      ]
    }
  }
}

extension QueueAlert {
  /// What `clock_offset_refused_share` tells the operator to do.
  fileprivate static let refusedShareFix =
    "most measured nodes are refused at once, so the coordinator's own clock may be the one wrong: check it "
    + "against a trusted time source first (docs/operations.md, \"Clock offset limits\", step 3)"

  /// What `node_liveness_credited` tells the operator to do.
  fileprivate static let livenessCreditedFix =
    "the node's clock is likely set back or ahead, and it hears no stop or cancel meanwhile: check its clock against "
    + "a trusted time source; when several nodes raise this at once, check the coordinator's own clock first, as a "
    + "bad forward step of it (clock_stepped_forward) leaves every node alive on credits (docs/operations.md, "
    + "\"Nodes alive on credits\")"

  /// What `clock_unmeasured_nodes` tells the operator to do.
  fileprivate static let unmeasuredFix =
    "these nodes get no work: find each in the node_clock_unmeasured lines (docs/operations.md, "
    + "\"Clock offset limits\")"
}

extension ClockOffsetFigures {
  /// The estimate and its bound, `none` for a reading that bounds the offset from below only, and the refuse limit.
  var metadata: Logger.Metadata {
    [
      "offset_milliseconds": "\(offsetMilliseconds)",
      "bound_milliseconds": "\(boundMilliseconds.map(String.init) ?? "none")",
      "refuse_milliseconds": "\(refuseMilliseconds)",
    ]
  }
}
