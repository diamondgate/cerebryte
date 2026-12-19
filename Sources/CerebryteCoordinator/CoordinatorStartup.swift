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
  /// until the first roster is published. `enrollmentLogWindow` is passed to `JobQueue.init`.
  public static func openQueue(
    stateDirectory: String, clock: any WallClock, sleeper: any Clock<Duration>,
    alerts: @escaping @Sendable (QueueAlert) -> Void,
    logger: Logger = Logger(label: "cerebryte-coordinator"),
    enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow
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
      database: database, roster: RosterHolder(fleet: trust), clock: clock, sleeper: sleeper, alerts: alerts,
      notices: noticeLogger(logger), enrollmentLogWindow: enrollmentLogWindow)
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
