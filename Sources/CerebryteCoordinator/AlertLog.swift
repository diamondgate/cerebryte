import CerebryteQueue
import Logging

extension CoordinatorServer {
  /// Logs each queue alert as a warning, for the operator's log collection to raise.
  public static func alertLogger(
    _ logger: Logger = Logger(label: "cerebryte-coordinator")
  ) -> @Sendable (QueueAlert) -> Void {
    { alert in logger.warning(alert.message, metadata: alert.metadata) }
  }
}

extension QueueAlert {
  fileprivate var message: Logger.Message {
    switch self {
    case .startedWithoutAcknowledgement: "a node reported a result for an attempt it was never told to start"
    case .schedulingSettingChanged: "a new roster moved a scheduling setting in force"
    case .livenessThresholdsAtEngineDefaults:
      "the roster bounds one node liveness threshold so that no valid pair exists; both are at the engine defaults"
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
    }
  }
}
