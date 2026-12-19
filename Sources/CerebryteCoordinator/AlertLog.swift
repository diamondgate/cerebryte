import CerebryteQueue
import Logging

extension CoordinatorServer {
  /// Logs each queue alert as a warning, for the operator's log collection to raise.
  public static func alertLogger(
    _ logger: Logger = Logger(label: "cerebryte-coordinator")
  ) -> @Sendable (QueueAlert) -> Void {
    { alert in logger.warning(alert.message, metadata: alert.metadata) }
  }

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
      }
    }
  }
}

extension QueueAlert {
  fileprivate var message: Logger.Message {
    switch self {
    case .startedWithoutAcknowledgement: "a node reported a result for an attempt it was never told to start"
    case .schedulingSettingChanged(let reason, _, _, _, _):
      switch reason {
      case .boundsClamped: "a new roster's narrower scheduling bounds moved a setting in force"
      case .boundsWidened:
        "a new roster's wider scheduling bounds let a setting in force move back toward its tuned value or default"
      case .tuningPinnedByRoster:
        "a new roster no longer bounds a scheduling setting, so it is back at its default"
      case .engineDefaultChanged: "a new engine default moved a scheduling setting in force"
      }
    case .livenessThresholdsAtEngineDefaults:
      "the roster bounds one node liveness threshold so that no valid pair exists; both are at the engine defaults"
    case .rosterCheckpointRefused: "roster_checkpoint_refused"
    case .rosterRefused: "roster_refused"
    case .rosterForkDetected: "roster_fork_detected"
    case .rosterStale: "roster_stale"
    case .nodeWithoutPrekey: "node_without_prekey"
    case .jobWithoutRecipient: "job_without_recipient"
    case .sealingCheckFailed: "sealing_check_failed"
    case .enrollmentWithoutToken: "enrollment_without_token"
    }
  }

  fileprivate var metadata: Logger.Metadata {
    switch self {
    case .startedWithoutAcknowledgement(let node, let jobID, let attempt):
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
    case .nodeWithoutPrekey(let node, let missing):
      ["node_id": "\(node)", "missing_seconds": "\(missing)"]
    case .jobWithoutRecipient(let jobID):
      ["job_id": "\(jobID)"]
    case .sealingCheckFailed(let check, let reason):
      ["check": "\(check.rawValue)", "reason": "\(reason)"]
    case .enrollmentWithoutToken(let tokenID, let suppressed):
      ["token_id": "\(tokenID)", "suppressed": "\(suppressed)"]
    }
  }
}
