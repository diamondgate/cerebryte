import CerebryteCoordinator
import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteQueue
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging
import ServiceLifecycle

/// The coordinator enrolling as a node (docs/spec/enrollment.md, "The coordinator"): the steps a worker takes, from
/// a bundle `cerebryte-coordinator enroll` hands over, each call answered by this coordinator's own handlers in
/// process, and the id pinned in its queue database.
enum CoordinatorEnrollment {
  /// Enrolls into `trust`, the trust `queue` loaded unless told otherwise, judging by the guarded time of
  /// `clockGuard`, the guard the queue judges by, and signing at its raw time. Its clock is measured against its own
  /// refuse limit, as every device's is, though answered by its own handlers it always reads about none.
  static func make(
    stateDirectory: String, queue: JobQueue, trust: FleetTrust? = nil, clockGuard: ClockGuard,
    alerts: AlertSink, logger: Logger
  ) -> DeviceEnrollment {
    let wallClock = clockGuard.clock
    return DeviceEnrollment(
      stateDirectory: stateDirectory,
      pin: CoordinatorPin(
        queue: queue, trust: trust ?? queue.fleetTrust, wallClock: wallClock, logger: logger),
      transport: InProcessEnrollmentTransport(
        api: CoordinatorAPI(queue: queue, clockGuard: clockGuard, logger: logger), logger: logger),
      wallClock: wallClock, signingClock: clockGuard.rawClock,
      clockCheck: EnrollmentClockCheck(
        limitMilliseconds: queue.clockOffsetLimits.refuseMilliseconds, elapsed: { clockGuard.elapsed }),
      alertResponseRefused: { requestID, reason in
        alerts.raise(
          .enrollmentResponseRefused,
          ["request_id": "\(requestID.uuidString.lowercased())", "reason": "\(reason)"])
      }, logger: logger)
  }
}

/// The coordinator's handlers, called in process with the requests a device sends over HTTP: from the coordinator's
/// own process, so as on its direct listener (``RequestOrigin/direct``), which enrollment needs.
struct InProcessEnrollmentTransport: EnrollmentTransport {
  let api: CoordinatorAPI
  let logger: Logger

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    do {
      return try await RequestOrigin.$current.withValue(.direct) {
        try await EnrollmentCalls.answer(call, from: api)
      }
    } catch {
      // An answer the API does not define: waited out like an unreachable coordinator, until the token closes.
      logger.error("enrollment_call_failed", metadata: ["error": "\(error)"])
      return .unreachable
    }
  }
}

/// Where the coordinator pins the id it enrolled as: its queue database. It checks the chain adopted again, as a
/// worker does before it stores it, and pins only the key the roster lists for the id, and only an identity that may
/// route and may run no job. The queue pins it only while its own current roster lists it as current, so an identity
/// revoked since the adoption is never pinned.
struct CoordinatorPin: EnrollmentPin {
  let queue: JobQueue
  /// The trust the queue loaded at start, which every roster it serves verifies from: the only trust the coordinator
  /// enrolls into. The trust file on disk is never consulted again, nor written.
  let trust: FleetTrust
  let wallClock: any VerifyingClock
  let logger: Logger

  func isPinned() async throws(DeviceEnrollmentError) -> Bool {
    do {
      return try await queue.coordinatorIdentity() != nil
    } catch {
      throw .identity(.storage(error.reason))
    }
  }

  func heldTrust() -> FleetTrust? { trust }

  /// Pins under the trust the queue loaded, whatever trust the adoption kept names: one kept under any other, as after
  /// the file was changed, is refused as the adoption is.
  func pin(_ adopted: AdoptedEnrollment, key: any CompositeSigningKey, under _: FleetTrust)
    async throws(EnrollmentStop)
  {
    guard (try? FleetTrustFile.encode(trust)) == adopted.trust else {
      throw .refused(reason: "fleet_trust_mismatch", responseRefused: true)
    }
    let verifier = trust.rosterVerifier(clock: wallClock, replayStore: InMemoryReplayStore())
    var head: VerifiedRoster?
    do {
      for encoded in adopted.rosters {
        head = try verifier.verify(encoded, current: head, highestEpochSeen: head?.document.epoch ?? 0)
      }
    } catch {
      throw .local(.adoption("\(error)"))
    }
    guard
      let head,
      head.entry(for: .rosterKey(adopted.nodeID))?.identityKey?.rawRepresentation
        == key.publicKey.rawRepresentation
    else { throw .local(.adoption("the node key is not the key the roster lists for \(adopted.nodeID)")) }
    let grants = GrantEvaluator(roster: head)
    let now = wholeSeconds(wallClock.now())
    guard grants.holds(.nodeRoute, by: adopted.nodeID, evidence: .none, at: now) == .allowed else {
      throw .refused(reason: "node_route_not_held")
    }
    guard grants.holds(.nodeJobsRun, by: adopted.nodeID, evidence: .none, at: now) != .allowed else {
      throw .refused(reason: "node_jobs_run_held")
    }
    let pinning: CoordinatorPinning
    do {
      pinning = try await queue.pinCoordinatorIdentity(
        nodeID: adopted.nodeID, publicKey: key.publicKey, requestID: adopted.requestID)
    } catch {
      throw .local(.adoption(error.reason))
    }
    if case .notCurrent(let standing) = pinning { throw .refused(reason: standing.rawValue) }
    logger.info(
      "enrollment_completed",
      metadata: [
        "node_id": "\(adopted.nodeID)", "request_id": "\(adopted.requestID.uuidString.lowercased())",
        "roster_version": "\(head.rosterVersion)",
      ])
  }
}

/// Takes the coordinator's enrollment steps while it serves: until it is enrolled, and after, to refuse a bundle
/// handed to it once enrolled. A local failure is logged and the steps resume after a pause, so a storage failure
/// never stops the coordinator serving.
struct EnrollmentService<Sleeper: Clock<Duration>>: Service {
  static var pauseAfterFailure: Duration { .seconds(30) }

  let enrollment: DeviceEnrollment
  let sleeper: Sleeper
  let logger: Logger

  func run() async {
    await cancelWhenGracefulShutdown {
      var enrollment = self.enrollment
      while (try? await sleeper.sleep(for: await step(&enrollment))) != nil {}
    }
  }

  /// Takes one step, and answers how long to wait before the next.
  private func step(_ enrollment: inout DeviceEnrollment) async -> Duration {
    do {
      return try await enrollment.advance() == .advanced ? .zero : DeviceEnrollment.pollInterval
    } catch {
      logger.error("enrollment_paused", metadata: ["error": "\(error)"])
      return Self.pauseAfterFailure
    }
  }
}

/// Reports at start who the coordinator is, once enrolled: `coordinator_identity` when the key in its state directory
/// is the one pinned and the current roster lists it as current, `coordinator_key_unusable` when the key is not the
/// one pinned, `coordinator_key_load_failed` when it could not be loaded for a reason that passes (``KeyLoadFailure``),
/// and `coordinator_identity_not_current` when the roster no longer lists it so. It serves either way.
enum CoordinatorIdentityCheck {
  static func log(stateDirectory: String, queue: JobQueue, logger: Logger) async {
    await log(queue: queue, logger: logger) { () throws(NodeIdentityError) in
      (try NodeKey.storage(in: stateDirectory), try NodeKey.load(in: stateDirectory))
    }
  }

  /// The report, of the key `load` gives and where it is held.
  static func log(
    queue: JobQueue, logger: Logger,
    load: () throws(NodeIdentityError) -> (storage: KeyStorage, key: any CompositeSigningKey)
  ) async {
    guard let pinned = await pinnedIdentity(queue, logger: logger) else { return }
    let storage: KeyStorage
    switch check(pinned, load) {
    case .usable(let held): storage = held
    case .unusable(let reason):
      logger.error(
        "coordinator_key_unusable", metadata: ["node_id": "\(pinned.nodeID)", "reason": "\(reason)"])
      return
    case .notLoaded(let cause):
      logger.warning(
        "coordinator_key_load_failed",
        metadata: [
          "node_id": "\(pinned.nodeID)", "reason": "transient", "cause": "\(cause)", "suppressed": "0",
          "failures": "1",
        ])
      return
    }
    let standing = await queue.coordinatorStanding(of: pinned)
    guard standing == .current else {
      logger.warning(
        "coordinator_identity_not_current",
        metadata: ["node_id": "\(pinned.nodeID)", "reason": "\(standing.rawValue)"])
      return
    }
    logger.info(
      "coordinator_identity", metadata: ["node_id": "\(pinned.nodeID)", "key_storage": "\(storage.rawValue)"])
  }

  private static func pinnedIdentity(_ queue: JobQueue, logger: Logger) async -> CoordinatorIdentity? {
    do {
      return try await queue.coordinatorIdentity()
    } catch {
      logger.error("coordinator_key_unusable", metadata: ["node_id": "unknown", "reason": "\(error.reason)"])
      return nil
    }
  }

  private enum KeyCheck {
    case usable(KeyStorage)
    /// Why the key cannot sign as the pin.
    case unusable(String)
    /// The cause of a load that failed for a reason that passes.
    case notLoaded(String)
  }

  private static func check(
    _ pinned: CoordinatorIdentity,
    _ load: () throws(NodeIdentityError) -> (storage: KeyStorage, key: any CompositeSigningKey)
  ) -> KeyCheck {
    do {
      let loaded = try load()
      return loaded.key.publicKey.rawRepresentation == pinned.publicKey
        ? .usable(loaded.storage) : .unusable("key_not_pinned")
    } catch .keyFile(.io(errno: ENOENT)) {
      return .unusable("key_missing")
    } catch {
      return error.keyLoadFailure.isTransient ? .notLoaded(error.keyLoadFailure.cause) : .unusable("\(error)")
    }
  }
}
