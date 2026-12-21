import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import Foundation
import Logging

/// Why the coordinator did not start.
public enum CoordinatorStartupError: Error, Equatable, CustomStringConvertible {
  case trust(FleetTrustFileError)
  case storage(StorageError)
  /// The stored roster chain failed re-verification (docs/operations.md, "Coordinator state").
  case rosterLoad(RosterLoadError)
  /// The stored roster `version` loaded, but applying it to the queue failed.
  case rosterApply(version: UInt64, QueueRejection)

  public var description: String {
    switch self {
    case .trust(let error): "\(error)"
    case .storage(let error): "coordinator database: \(error)"
    case .rosterLoad(let error): "stored \(error); see docs/operations.md, \"Coordinator state\""
    case .rosterApply(let version, let rejection):
      "applying stored roster version \(version): \(rejection.reason)"
    }
  }
}

extension CoordinatorServer {
  /// Opens the coordinator's state for `serve`: the fleet trust file, the database, then the stored roster
  /// chain, re-verified from version 1. An empty store starts with no roster, answering `roster_unavailable`
  /// until the first roster is published. `enrollmentLogWindow`, `nodeWithoutPrekeyAfter`, `nodeMetricsStaleAfter`
  /// and `exportsNodeReports` are passed to `JobQueue.init`, and each one not at its default is logged as
  /// `coordinator_setting_changed`.
  public static func openQueue(
    stateDirectory: String, clock: any WallClock, sleeper: any Clock<Duration>,
    alerts: @escaping @Sendable (QueueAlert) -> Void,
    metrics: MetricRegistry, logger: Logger = Logger(label: "cerebryte-coordinator"),
    enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow,
    nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter,
    nodeMetricsStaleAfter: Int64 = JobQueue.defaultNodeMetricsStaleAfter, exportsNodeReports: Bool = true
  ) async throws(CoordinatorStartupError) -> JobQueue {
    let trust: FleetTrust
    let database: Database
    do {
      trust = try FleetTrustFile.load(from: stateDirectory)
    } catch {
      throw .trust(error)
    }
    do {
      database = try StateDatabase.open(
        CoordinatorDatabase.kind, in: stateDirectory, at: wholeSeconds(clock.now()))
    } catch {
      throw .storage(error)
    }
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: trust), clock: clock, sleeper: sleeper,
      metrics: metrics,
      alerts: alerts, notices: noticeLogger(logger), enrollmentLogWindow: enrollmentLogWindow,
      nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfter, nodeMetricsStaleAfter: nodeMetricsStaleAfter,
      exportsNodeReports: exportsNodeReports)
    warnOfChangedSettings(
      [
        ("enrollment_alert_window_seconds", enrollmentLogWindow, JobQueue.defaultEnrollmentLogWindow),
        ("node_without_prekey_after_seconds", nodeWithoutPrekeyAfter, JobQueue.defaultNodeWithoutPrekeyAfter),
        ("node_metrics_stale_after_seconds", nodeMetricsStaleAfter, JobQueue.defaultNodeMetricsStaleAfter),
      ], logger: logger)
    warnOfChangedSettings(
      [("metrics_export_node_reports", exportsNodeReports ? "on" : "off", "on")], logger: logger)
    let started = ContinuousClock.now
    let loaded: RosterLoad
    do {
      loaded = try await queue.loadRoster()
    } catch {
      switch error {
      case .load(let error):
        logger.error(
          "roster_load_failed",
          metadata: ["version": "\(error.version.map(String.init) ?? "none")", "reason": "\(error.token)"])
        throw .rosterLoad(error)
      case .apply(let version, let rejection):
        logger.error(
          "roster_apply_failed", metadata: ["version": "\(version)", "reason": "\(rejection.reason)"])
        throw .rosterApply(version: version, rejection)
      }
    }
    let elapsed = ContinuousClock.now - started
    logger.info("roster_loaded", metadata: loaded.metadata(at: wholeSeconds(clock.now()), loadTime: elapsed))
    return queue
  }
}

extension CoordinatorServer {
  /// Warns of each setting not at its default, so a change to one is seen in the log.
  static func warnOfChangedSettings(
    _ settings: [(name: String, value: Int64, standard: Int64)], logger: Logger
  ) {
    warnOfChangedSettings(settings.map { ($0.name, "\($0.value)", "\($0.standard)") }, logger: logger)
  }

  static func warnOfChangedSettings(
    _ settings: [(name: String, value: String, standard: String)], logger: Logger
  ) {
    for setting in settings where setting.value != setting.standard {
      logger.warning(
        "coordinator_setting_changed",
        metadata: [
          "setting": "\(setting.name)", "value": "\(setting.value)", "default": "\(setting.standard)",
        ])
    }
  }
}

extension RosterLoad {
  fileprivate func metadata(at now: Int64, loadTime: Duration) -> Logger.Metadata {
    let milliseconds =
      loadTime.components.seconds * 1000 + loadTime.components.attoseconds / 1_000_000_000_000_000
    guard let held else { return ["version": "none", "chain_length": "0", "load_ms": "\(milliseconds)"] }
    return [
      "version": "\(held.head.rosterVersion)", "epoch": "\(held.head.document.epoch)",
      "chain_length": "\(chainLength)",
      "checkpoint_age_seconds": "\(held.staleness.age(at: now).map(String.init) ?? "none")",
      "development": "\(held.head.acceptedUnderDevelopmentKey)", "load_ms": "\(milliseconds)",
    ]
  }
}
