import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// Why the worker was not set up or did not start.
public enum WorkerStartupError: Error, Equatable, CustomStringConvertible {
  case trust(FleetTrustFileError)
  case storage(StorageError)
  case identity(NodeIdentityError)
  case capacity(NodeCapacityError)
  /// The stored roster chain failed re-verification against the trust file.
  case rosterLoad(RosterLoadError)
  /// A private prekey file could not be read.
  case prekeys(PrekeyFileError)
  /// An enrollment file could not be used.
  case enrollment(EnrollmentFileError)
  /// The chain an enrollment adopted could not be stored; the next start tries again.
  case adoption(String)
  /// Stopped before the worker was enrolled; the next start resumes the enrollment.
  case stopped

  public var description: String {
    switch self {
    case .trust(let error): "\(error)"
    case .storage(let error): "worker database: \(error)"
    case .identity(.notInitialized):
      "this state directory has no node id: run `cerebryte-worker init` first"
    case .identity(.pinnedToAnotherNode(let pinned)):
      "this state directory belongs to node \(pinned); a node id is never changed"
    case .identity(let error): "node identity: \(error)"
    case .capacity(.negativeReserve): "the system reserve must not be negative"
    case .capacity(.reserveNotBelowPhysicalMemory(let reserve, let physical)):
      "a system reserve of \(reserve) bytes leaves nothing of \(physical) bytes of memory for jobs"
    case .rosterLoad(let error): "stored \(error); see docs/operations.md, \"Worker state\""
    case .prekeys(.malformed(let path)):
      "\(path) is not a prekey this node wrote; see docs/operations.md, \"Worker state\""
    case .prekeys(.storage(let error)): "prekeys: \(error)"
    case .enrollment(let error): "\(error)"
    case .adoption(let error): "the enrolled roster chain could not be stored: \(error)"
    case .stopped: "stopped before the worker was enrolled"
    }
  }
}

/// Sets up a worker's state directory and opens what `run` needs from it.
public enum WorkerStartup {
  /// Creates the node key in `stateDirectory` and pins `nodeID` with it in `worker.sqlite`. Running it again with
  /// the same id returns the same identity.
  public static func initialize(
    stateDirectory: String, nodeID: String, at now: Int64
  ) throws(WorkerStartupError) -> NodeIdentity {
    let database = try openDatabase(in: stateDirectory, at: now)
    do {
      return try NodeIdentity.initialize(
        nodeID: nodeID, stateDirectory: stateDirectory, database: database, at: now)
    } catch {
      throw .identity(error)
    }
  }

  /// Opens the worker in `stateDirectory`, with the fleet trust file there and the stored roster chain re-verified
  /// against it, and detects its capacity net of the system reserve: `systemReserveBytes`, or the computed one. A
  /// directory with no node id and no trust file enrolls first, from the bundle `enroll` hands over, which may take
  /// as long as the operator does. Logs `worker_started`, or `roster_load_failed` when the chain fails.
  public static func open(
    stateDirectory: String, coordinator: CoordinatorAddress, systemReserveBytes: Int64?,
    alertThresholds: WorkerAlertThresholds, limits: WorkerLimits, detector: some CapacityDetector,
    memory: any MemoryWatch, wallClock: any WallClock, clock: any Clock<Duration>, logger: Logger
  ) async throws(WorkerStartupError) -> WorkerEngine {
    try await open(
      stateDirectory: stateDirectory, coordinator: coordinator,
      transport: HTTPCoordinatorTransport(
        address: coordinator, claimWaitMaximumSeconds: limits.claimWaitMaximumSeconds, logger: logger),
      systemReserveBytes: systemReserveBytes, alertThresholds: alertThresholds, limits: limits,
      detector: detector, memory: memory, wallClock: wallClock, clock: clock, logger: logger)
  }

  static func open(
    stateDirectory: String, coordinator: CoordinatorAddress,
    transport: some CoordinatorTransport & EnrollmentTransport, systemReserveBytes: Int64?,
    alertThresholds: WorkerAlertThresholds, limits: WorkerLimits, detector: some CapacityDetector,
    memory: any MemoryWatch, wallClock: any WallClock, clock: any Clock<Duration>, logger: Logger
  ) async throws(WorkerStartupError) -> WorkerEngine {
    let database = try openDatabase(in: stateDirectory, at: wholeSeconds(wallClock.now()))
    if try WorkerEnrollment.isNeeded(stateDirectory: stateDirectory, database: database) {
      var enrollment = WorkerEnrollment(
        stateDirectory: stateDirectory, database: database, transport: transport, wallClock: wallClock,
        alerts: alertLogger(logger), logger: logger)
      try await enrollment.run(clock: clock)
    }
    let trust: FleetTrust
    do {
      trust = try FleetTrustFile.load(from: stateDirectory)
    } catch {
      throw .trust(error)
    }
    let identity: NodeIdentity
    let capacity: Capacity
    do {
      identity = try NodeIdentity.load(stateDirectory: stateDirectory, database: database)
    } catch {
      throw .identity(error)
    }
    do throws(NodeCapacityError) {
      capacity = try NodeCapacity.allocatable(detectedBy: detector, systemReserveBytes: systemReserveBytes)
    } catch {
      throw .capacity(error)
    }
    let engine: WorkerEngine
    do throws(WorkerStartupError) {
      engine = try WorkerEngine(
        WorkerEnvironment(
          identity: identity, trust: trust, database: database,
          prekeyFiles: PrekeyFiles(stateDirectory: stateDirectory), capacity: capacity, transport: transport,
          executor: DiagnosticExecutor(clock: clock), memory: memory, wallClock: wallClock, clock: clock,
          alertThresholds: alertThresholds, limits: limits, alerts: alertLogger(logger), logger: logger))
    } catch {
      if case .rosterLoad(let error) = error {
        logger.error(
          "roster_load_failed",
          metadata: ["version": "\(error.version.map(String.init) ?? "none")", "reason": "\(error.token)"])
      }
      throw error
    }
    let physical = detector.physicalMemoryBytes
    let rosterVersion = await engine.heldRosterVersion
    logger.info(
      "worker_started",
      metadata: [
        "node_id": "\(identity.nodeID)", "coordinator": "\(coordinator.url.absoluteString)",
        "roster_version": "\(rosterVersion.map(String.init) ?? "none")",
        "physical_memory_bytes": "\(physical)", "system_reserve_bytes": "\(physical - capacity.memoryBytes)",
        "memory_bytes": "\(capacity.memoryBytes)", "cpu_millis": "\(capacity.cpuMillis)",
        "gpus": "\(capacity.gpus)",
      ])
    return engine
  }

  private static func openDatabase(in stateDirectory: String, at now: Int64) throws(WorkerStartupError)
    -> Database
  {
    do {
      return try StateDatabase.open(WorkerDatabase.kind, in: stateDirectory, at: now)
    } catch {
      throw .storage(error)
    }
  }

  /// Logs each alert as a warning whose message is its token, with `alert` set to `true` so alert rules can tell
  /// it from the line logged for every occurrence, until the alert webhook exists.
  public static func alertLogger(_ logger: Logger) -> @Sendable (WorkerAlert) -> Void {
    { alert in
      var metadata = alert.metadata
      metadata["alert"] = "true"
      logger.warning("\(alert.token)", metadata: metadata)
    }
  }
}

extension WorkerAlert {
  /// The stable token an alert is logged under.
  var token: String {
    switch self {
    case .rosterRefused: "roster_refused"
    case .rosterCheckpointRefused: "roster_checkpoint_refused"
    case .rosterForkDetected: "roster_fork_detected"
    case .rosterStale: "roster_stale"
    case .identityKeyMismatch: "identity_key_mismatch"
    case .cancelRefused: "cancel_refused"
    case .resultDeliveryUnconfirmed: "result_delivery_unconfirmed"
    case .coordinatorUnreachable: "coordinator_unreachable"
    case .attemptsFencedRepeatedly: "attempts_fenced_repeatedly"
    case .clockSkewSuspected: "clock_skew_suspected"
    case .prekeyUnpublished: "prekey_unpublished"
    case .payloadUnsealFailed: "payload_unseal_failed"
    case .prekeyChurn: "prekey_churn"
    case .enrollmentResponseRefused: "enrollment_response_refused"
    }
  }

  var metadata: Logger.Metadata {
    switch self {
    case .rosterRefused(let reason, let claimedVersion):
      [
        "reason": "\(reason)", "source": "\(WorkerRosterSource.heartbeat.rawValue)",
        "claimed_version": "\(claimedVersion.map(String.init) ?? "none")",
      ]
    case .rosterCheckpointRefused(let reason, let source):
      ["reason": "\(reason)", "source": "\(source.rawValue)"]
    case .rosterForkDetected(let version, let held, let published):
      ["version": "\(version)", "held_hash": "\(held)", "published_hash": "\(published)"]
    case .rosterStale(let age, let bound):
      ["age_seconds": "\(age.map(String.init) ?? "none")", "bound_seconds": "\(bound)"]
    case .identityKeyMismatch(let rosterVersion):
      ["roster_version": "\(rosterVersion)"]
    case .cancelRefused(let jobID, let attempt, let reason),
      .resultDeliveryUnconfirmed(let jobID, let attempt, let reason):
      ["job_id": "\(jobID)", "attempt": "\(attempt)", "reason": "\(reason)"]
    case .coordinatorUnreachable(let unanswered):
      ["unanswered_seconds": "\(unanswered)"]
    case .attemptsFencedRepeatedly(let count, let window):
      ["count": "\(count)", "window_seconds": "\(window)"]
    case .clockSkewSuspected(let reason):
      ["reason": "\(reason)"]
    case .prekeyUnpublished(let unpublished):
      ["unpublished_seconds": "\(unpublished)"]
    case .payloadUnsealFailed(let jobID, let attempt):
      ["job_id": "\(jobID)", "attempt": "\(attempt)"]
    case .prekeyChurn(let id, let reason):
      ["coordinator_prekey_id": "\(id.lowercased)", "reason": "\(reason)"]
    case .enrollmentResponseRefused(let requestID, let reason):
      ["request_id": "\(requestID.lowercased)", "reason": "\(reason)"]
    }
  }
}
