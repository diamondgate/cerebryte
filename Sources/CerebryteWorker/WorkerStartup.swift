import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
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
  /// The clock mark could not be read.
  case clockMark(String)

  public var description: String {
    switch self {
    case .trust(let error): "\(error)"
    case .storage(let error): "worker database: \(error)"
    case .identity(.notEnrolled):
      "this state directory has a trust file but no node id: it was never enrolled; enroll into a new, empty "
        + "state directory"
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
    case .clockMark(let error): "clock mark: \(error)"
    }
  }
}

/// Opens what `run` needs from a worker's state directory, enrolling it first if it is new.
public enum WorkerStartup {
  /// Opens the worker in `stateDirectory`, with the fleet trust file there and the stored roster chain re-verified
  /// against it, and detects its capacity net of the system reserve: `systemReserveBytes`, or the computed one. A
  /// directory with no node id and no trust file enrolls first, from the bundle `enroll` hands over, which may take
  /// as long as the operator does. The engine judges time by the clock guard `clocks` makes on the worker's
  /// database, which a clock behind its mark still opens. Logs `worker_started`, or `roster_load_failed` when the
  /// chain fails. The worker's metrics start here, once it is enrolled, stamped at raw time. Its heartbeats and
  /// reports travel in one session with the coordinator, its claims in another, and its enrollment outside both.
  public static func open(
    stateDirectory: String, coordinator: CoordinatorAddress, systemReserveBytes: Int64?,
    alertThresholds: WorkerAlertThresholds, limits: WorkerLimits, detector: some CapacityDetector,
    memory: any MemoryWatch, clocks: NodeClocks, clock: any Clock<Duration>, logger: Logger
  ) async throws(WorkerStartupError) -> WorkerEngine {
    try await open(
      stateDirectory: stateDirectory, coordinator: coordinator,
      transport: SessionCoordinatorTransport(
        address: coordinator, claimWaitMaximumSeconds: limits.claimWaitMaximumSeconds, logger: logger),
      systemReserveBytes: systemReserveBytes, alertThresholds: alertThresholds, limits: limits,
      detector: detector, memory: memory, clocks: clocks, clock: clock, logger: logger)
  }

  static func open(
    stateDirectory: String, coordinator: CoordinatorAddress,
    transport: some CoordinatorTransport & EnrollmentTransport, systemReserveBytes: Int64?,
    alertThresholds: WorkerAlertThresholds, limits: WorkerLimits, detector: some CapacityDetector,
    memory: any MemoryWatch, clocks: NodeClocks, clock: any Clock<Duration>, logger: Logger
  ) async throws(WorkerStartupError) -> WorkerEngine {
    let database = try openDatabase(in: stateDirectory, at: wholeSeconds(clocks.system.now()))
    let clockGuard: ClockGuard
    do {
      clockGuard = try clocks.clockGuard(on: database)
    } catch {
      throw .clockMark("\(error)")
    }
    if try WorkerEnrollment.isNeeded(stateDirectory: stateDirectory, database: database) {
      // Enrollment judges the bundle by guarded time, as everything the worker verifies.
      var enrollment = WorkerEnrollment(
        stateDirectory: stateDirectory, database: database, transport: transport, clockGuard: clockGuard,
        clockOffsetRefuseMilliseconds: limits.clockOffsetRefuseMilliseconds, alerts: alertLogger(logger),
        logger: logger)
      try await enrollment.run(clock: clock)
    }
    // From here the worker measures its clock against the coordinator's, and until it has, it adopts no forward
    // step. Not while enrolling: it has nothing to measure by until enrolled, and a step left unadopted would keep
    // it refusing its approval, signed on the new time.
    clockGuard.observeAgreement(.unsure)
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
    let metrics = MetricRegistry(
      role: .worker, nodeID: MetricNodeID(identity.nodeID),
      startedAt: clockGuard.rawClock.now().timeIntervalSince1970)
    let engine: WorkerEngine
    do throws(WorkerStartupError) {
      engine = try WorkerEngine(
        WorkerEnvironment(
          identity: identity, trust: trust, database: database,
          prekeyFiles: PrekeyFiles(stateDirectory: stateDirectory),
          clockResetHandoff: ClockResetHandoff(stateDirectory: stateDirectory), capacity: capacity,
          metrics: metrics,
          transport: transport,
          executor: DiagnosticExecutor(clock: clock), memory: memory, clockGuard: clockGuard, clock: clock,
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
    metrics.set(MetricCatalog.workerSystemReserveBytes, to: Double(physical - capacity.memoryBytes))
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
    case .clockBehind: "clock_behind"
    case .clockSteppedForward: "clock_stepped_forward"
    case .clockResetApplied: "clock_reset_applied"
    case .clockOffsetWarning: "clock_offset_warning"
    case .clockOffsetRefused: "clock_offset_refused"
    case .prekeyUnpublished: "prekey_unpublished"
    case .payloadUnsealFailed: "payload_unseal_failed"
    case .prekeyChurn: "prekey_churn"
    case .enrollmentResponseRefused: "enrollment_response_refused"
    }
  }

  var metadata: Logger.Metadata {
    switch self {
    case .rosterRefused(let reason, let claimedVersion, let source):
      [
        "reason": "\(reason)", "source": "\(source.rawValue)",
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
    case .clockBehind(let behindSeconds, let highWater):
      ["behind_seconds": "\(behindSeconds)", "high_water": "\(highWater)"]
    case .clockSteppedForward(let stepSeconds, let settleSeconds):
      ["step_seconds": "\(stepSeconds)", "settle_seconds": "\(settleSeconds)"]
    case .clockResetApplied(let replacedHighWater, let highWater, let resetHash):
      [
        "replaced_high_water": "\(replacedHighWater)", "high_water": "\(highWater)",
        "reset_hash": "\(resetHash)",
      ]
    case .clockOffsetWarning(let reported), .clockOffsetRefused(let reported):
      reported.metadata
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
