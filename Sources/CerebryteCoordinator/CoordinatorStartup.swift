import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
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
  /// The clock mark could not be read.
  case clockMark(String)

  public var description: String {
    switch self {
    case .trust(let error): "\(error)"
    case .storage(let error): "coordinator database: \(error)"
    case .rosterLoad(let error): "stored \(error); see docs/operations.md, \"Coordinator state\""
    case .rosterApply(let version, let rejection):
      "applying stored roster version \(version): \(rejection.reason)"
    case .clockMark(let error): "clock mark: \(error)"
    }
  }
}

/// The coordinator's queue, judging time by its clock guard, and the guard.
public struct OpenedQueue: Sendable {
  public let queue: JobQueue
  public let clockGuard: ClockGuard
}

extension CoordinatorServer {
  /// Opens the coordinator's state for `serve`: the fleet trust file, the database, the clock guard on it, then
  /// the stored roster chain, re-verified from version 1. The queue judges time by the guard, and a clock behind
  /// its mark still opens. An empty store starts with no roster, answering `roster_unavailable` until the first
  /// roster is published. `enrollmentLogWindow`, `nodeWithoutPrekeyAfter`, `clockRefusalsExclusionThreshold`,
  /// `nodeMetricsStaleAfter`, `exportsNodeReports`, `clockOffsetWindow`, `clockOffsetRestartFloor`,
  /// `clockOffsetRestartDriftPPM`, `clockOffsetLimits` and `clockUnmeasuredAfter` are passed to
  /// `JobQueue.init`, and each one not at its default, as the queue takes it, or of the clock guard's
  /// settings, is logged as `coordinator_setting_changed`.
  public static func openQueue(
    stateDirectory: String, clocks: NodeClocks, sleeper: any Clock<Duration>,
    alerts: @escaping @Sendable (QueueAlert) -> Void,
    metrics: MetricRegistry, logger: Logger = Logger(label: "cerebryte-coordinator"),
    enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow,
    nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter,
    clockRefusalsExclusionThreshold: Int64 = JobQueue.defaultClockRefusalsExclusionThreshold,
    nodeMetricsStaleAfter: Int64 = JobQueue.defaultNodeMetricsStaleAfter, exportsNodeReports: Bool = true,
    clockOffsetWindow: Int64 = JobQueue.defaultClockOffsetWindow,
    clockOffsetRestartFloor: Int64 = JobQueue.defaultClockOffsetRestartFloor,
    clockOffsetRestartDriftPPM: Int64 = JobQueue.defaultClockOffsetRestartDriftPPM,
    clockOffsetLimits: ClockOffsetLimitSettings = .defaults,
    clockUnmeasuredAfter: Int64 = JobQueue.defaultClockUnmeasuredAfter
  ) async throws(CoordinatorStartupError) -> OpenedQueue {
    let trust: FleetTrust
    let database: Database
    let clockGuard: ClockGuard
    do {
      trust = try FleetTrustFile.load(from: stateDirectory)
    } catch {
      throw .trust(error)
    }
    do {
      database = try StateDatabase.open(
        CoordinatorDatabase.kind, in: stateDirectory, at: wholeSeconds(clocks.system.now()))
    } catch {
      throw .storage(error)
    }
    do {
      clockGuard = try clocks.clockGuard(on: database)
    } catch {
      throw .clockMark("\(error)")
    }
    let clock = clockGuard.clock
    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: trust), clock: clock, sleeper: sleeper,
      metrics: metrics,
      alerts: alerts, notices: noticeLogger(logger), enrollmentLogWindow: enrollmentLogWindow,
      nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfter, clockRefusals: { clockGuard.refusals },
      clockRefusalsExclusionThreshold: clockRefusalsExclusionThreshold,
      nodeMetricsStaleAfter: nodeMetricsStaleAfter,
      exportsNodeReports: exportsNodeReports, clockOffsetWindow: clockOffsetWindow,
      clockOffsetRestartFloor: clockOffsetRestartFloor,
      clockOffsetRestartDriftPPM: clockOffsetRestartDriftPPM, clockOffsetLimits: clockOffsetLimits,
      clockUnmeasuredAfter: clockUnmeasuredAfter,
      elapsed: { clockGuard.elapsed },
      latestClockReset: { clockGuard.latestReset })
    warnOfChangedSettings(
      [
        ("enrollment_alert_window_seconds", enrollmentLogWindow, JobQueue.defaultEnrollmentLogWindow),
        ("node_without_prekey_after_seconds", nodeWithoutPrekeyAfter, JobQueue.defaultNodeWithoutPrekeyAfter),
        (
          "clock_refusals_exclusion_threshold", clockRefusalsExclusionThreshold,
          JobQueue.defaultClockRefusalsExclusionThreshold
        ),
        ("node_metrics_stale_after_seconds", nodeMetricsStaleAfter, JobQueue.defaultNodeMetricsStaleAfter),
        ("clock_offset_window", queue.clockOffsets.window, JobQueue.defaultClockOffsetWindow),
        (
          "clock_offset_restart_floor_milliseconds", queue.clockOffsets.tolerance.floorMilliseconds,
          JobQueue.defaultClockOffsetRestartFloor
        ),
        (
          "clock_offset_restart_drift_ppm", queue.clockOffsets.tolerance.driftPartsPerMillion,
          JobQueue.defaultClockOffsetRestartDriftPPM
        ),
        (
          "clock_offset_unmeasured_after_seconds", queue.clockUnmeasuredAfter,
          JobQueue.defaultClockUnmeasuredAfter
        ),
      ] + queue.clockOffsetLimits.values + clockGuard.settings.values, logger: logger)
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
    return OpenedQueue(queue: queue, clockGuard: clockGuard)
  }
}

extension CoordinatorServer {
  /// Seconds between two `clock_reset_refused` lines for one reason (`clock_reset_refusal_log_window_seconds`).
  public static let defaultClockResetRefusalLogWindow: Int64 = 60
  public static let clockResetRefusalLogWindowRange: ClosedRange<Int64> = 1...3_600

  /// Seconds between two checks that the listeners' addresses are still held
  /// (`listener_address_check_interval_seconds`).
  public static let defaultListenerAddressCheckInterval: Int64 = 10
  public static let listenerAddressCheckIntervalRange: ClosedRange<Int64> = 1...300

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
