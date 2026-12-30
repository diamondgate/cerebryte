import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// The roster the gateway judges by (docs/spec/gateway.md, "Roster"): the chain from version 1 and the newest
/// checkpoint, in `gateway.sqlite`, verified from `fleet-trust.json` and kept current through the signed directory,
/// read in its own session with the coordinator. It checks its coordinator against it, as every initiator does, and
/// its sessions' peers and their grants. It is fresh while a checkpoint for the roster held is within the bound
/// workers apply to work without secrets, as clients hold themselves to: past it, the gateway opens no session with the
/// coordinator, answers no hello and lists no route.
final class GatewayRoster: SessionRoster {
  /// The work whose staleness bound the gateway holds itself to for its sessions, its listing and a request's reads and
  /// cancel: that of work without secrets. A start spends the provider credential, and is held to the bound for
  /// secret-bearing work instead (``ModelRequests/startWork``, #336).
  static let boundingWork = WorkKind.other
  /// How long each directory request stays valid, as for every request answered at once.
  static let directoryRequestLifetime: Int64 = 120

  private let store: RosterStore
  private let identity: SessionIdentity
  private let clock: any VerifyingClock
  private let signingClock: any SigningClock
  private let metrics: MetricRegistry
  private let logger: Logger
  private let current: Mutex<HeldRoster>
  /// Called with the roster held after each adoption, outside the lock.
  private let adopted = Mutex<(@Sendable (HeldRoster) -> Void)?>(nil)

  /// Loads the chain and checkpoint stored, re-verified from `trust`. A gateway holds a roster from the moment it
  /// enrolls; a chain that fails re-verification is an error, and the gateway does not start on it.
  init(
    database: Database, trust: FleetTrust, identity: SessionIdentity, clock: any VerifyingClock,
    signingClock: any SigningClock, metrics: MetricRegistry, logger: Logger
  ) throws(GatewayStartupError) {
    let store = RosterStore(database: database, trust: trust, clock: clock)
    let loaded: RosterLoad
    do {
      loaded = try store.load()
    } catch {
      throw .roster(error)
    }
    guard let held = loaded.held else { throw .identity(.notEnrolled) }
    if let refusal = loaded.checkpointRefusal {
      logger.warning(
        "roster_checkpoint_refused", metadata: ["reason": "\(refusal.reason)", "source": "load"])
    }
    self.store = store
    self.identity = identity
    self.clock = clock
    self.signingClock = signingClock
    self.metrics = metrics
    self.logger = logger
    current = Mutex(held)
    exportMetrics()
  }

  /// Runs `action` with the roster held after each adoption from now on. Set once, as the gateway is composed.
  func onAdoption(_ action: @escaping @Sendable (HeldRoster) -> Void) {
    adopted.withLock { $0 = action }
  }

  /// The roster and checkpoint held now.
  var held: HeldRoster { current.withLock { $0 } }

  func heldRoster() async -> HeldRoster? { held }

  /// Whether a checkpoint for the roster held is within the bound at `now`. As ``SessionRoster`` asks; the gateway's
  /// own checks take ``isFresh(on:)``.
  func isFresh(at now: Int64) -> Bool { held.staleness.permits(Self.boundingWork, at: now) }

  /// Whether a checkpoint for the roster held is within the bound at the time `clock` reads. A verifying clock, so a
  /// raw reading cannot be judged by.
  func isFresh(on clock: any VerifyingClock) -> Bool { isFresh(at: wholeSeconds(clock.now())) }

  func fresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    if isFresh(on: clock) { return held }
    try await refresh(through: carrier)
    guard isFresh(on: clock) else { throw .rosterStale }
    return held
  }

  /// Asks the directory for the rosters after the newest held, each request signed by the gateway's key under that
  /// roster, until it holds the coordinator's current roster or the coordinator has nothing newer; adopts every roster
  /// and the checkpoint delivered that verify. A refusal that carries rosters is caught up from too. A request refused
  /// because the coordinator's roster changed under it is sent once more. Answers the roster held then.
  @discardableResult
  func refresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    var resentAfterRosterChange = false
    while true {
      let (delivered, refusal): (DeliveredRosters?, CoordinatorProblem?) =
        switch try await ask(carrier, after: held) {
        case .answer(let rosters): (rosters, nil)
        case .refused(let problem): (problem.rosters, problem)
        }
      if let delivered, try receive(delivered) {
        if held.head.rosterVersion >= delivered.rosterVersion { return held }
        continue
      }
      guard let refusal else { return held }
      if refusal.isRosterChanged, !resentAfterRosterChange {
        resentAfterRosterChange = true
        continue
      }
      throw .refused(refusal)
    }
  }

  /// Adopts the rosters delivered, in order, stopping at the first refused, then the checkpoint once the gateway holds
  /// the roster it names, each held as soon as it is stored, so what the gateway judges by never falls behind what its
  /// database holds. Whether the roster or the checkpoint held moved; a storage error is logged as
  /// `roster_store_unavailable` and thrown once what was stored before it is held. Adopted under the lock every read
  /// of the roster held takes, so the rosters adopted are held in order: a read waits for one delivery at most, the
  /// rosters of one directory reply, which fits in one frame, each verified and stored, its checkpoint, and at most
  /// one verification of the chain stored.
  @discardableResult
  func receive(_ delivery: DeliveredRosters) throws(ClientFailure) -> Bool {
    let (moved, failed) = current.withLock { (held: inout HeldRoster) -> (HeldRoster?, Bool) in
      let before = (head: held.head.contentHash, checkpoint: held.checkpoint?.issuedAt)
      let failed = !adopt(delivery, onto: &held)
      let moved = held.head.contentHash != before.head || held.checkpoint?.issuedAt != before.checkpoint
      return (moved ? held : nil, failed)
    }
    if let moved {
      exportMetrics()
      adopted.withLock { $0 }?(moved)
    }
    if failed { throw .storeUnavailable }
    return moved != nil
  }

  /// Gauges the roster held and its checkpoint's age, as the gateway's.
  func exportMetrics() {
    let held = self.held
    let verifier = [LabelValue(VerifierLabel.gateway)]
    metrics.set(MetricCatalog.authzRosterVersion, to: Double(held.head.rosterVersion), labels: verifier)
    if let age = held.staleness.age(at: wholeSeconds(clock.now())) {
      metrics.set(MetricCatalog.authzRosterAgeSeconds, to: Double(age), labels: verifier)
    } else {
      metrics.clear(MetricCatalog.authzRosterAgeSeconds)
    }
  }

  /// Adopts `delivery` onto `held`, holding each roster and the checkpoint as it is stored; false at a storage error.
  /// A roster the database stores already, as one stored by an adoption whose next step failed would be, has the
  /// gateway hold what the database holds.
  private func adopt(_ delivery: DeliveredRosters, onto held: inout HeldRoster) -> Bool {
    var caughtUp = false
    for encoded in delivery.rosters {
      do {
        let adoption = try store.adopt(encoded, onto: held)
        guard adoption.adopted, let adopted = adoption.held else {
          // A repeat: stored before, perhaps by an adoption whose next step failed, so held from the database, once
          // a delivery, since reading it re-verifies the whole chain.
          if !caughtUp { catchUp(&held) }
          caughtUp = true
          continue
        }
        held = adopted
        logAdoption(of: adopted.head, from: "directory")
      } catch .roster(let rejection) {
        refused(rejection, of: encoded, after: held.head)
        break
      } catch {
        return storeFailed()
      }
    }
    guard let checkpoint = delivery.checkpoint, held.head.rosterVersion == delivery.rosterVersion else {
      return true
    }
    do {
      held = try store.adoptCheckpoint(checkpoint, onto: held)
    } catch .checkpoint(let rejection) {
      refused(rejection, of: checkpoint, checkpointOf: held.head)
    } catch {
      return storeFailed()
    }
    return true
  }

  /// Logs a storage error. Always false.
  private func storeFailed() -> Bool {
    logger.warning("roster_store_unavailable", metadata: ["source": "directory"])
    return false
  }

  /// Holds the chain and checkpoint the database stores, re-verified, when its head is newer than `held`'s. The
  /// newest stored version is read first, so the whole chain is verified again only when it is ahead of the roster
  /// held. A store that can't be read, or a chain that fails, is logged and leaves `held` as it is; a stored
  /// checkpoint the load refuses is logged as the load at start logs it.
  private func catchUp(_ held: inout HeldRoster) {
    do {
      guard try store.storedHeadVersion() > Int64(clamping: held.head.rosterVersion) else { return }
    } catch {
      logger.warning("roster_store_unavailable", metadata: ["source": "store"])
      return
    }
    let loaded: RosterLoad
    do {
      loaded = try store.load()
    } catch {
      logger.error(
        "roster_load_failed",
        metadata: [
          "version": "\(error.version.map(String.init) ?? "none")", "reason": "\(error.token)",
          "source": "store",
        ])
      return
    }
    guard let stored = loaded.held, stored.head.rosterVersion > held.head.rosterVersion else { return }
    if let refusal = loaded.checkpointRefusal {
      logger.warning(
        "roster_checkpoint_refused", metadata: ["reason": "\(refusal.reason)", "source": "store"])
    }
    logAdoption(of: stored.head, from: "store")
    held = stored
  }

  private func ask(
    _ carrier: any DirectoryCarrier, after held: HeldRoster
  ) async throws(ClientFailure) -> CarrierAnswer<DeliveredRosters> {
    let request = try directoryRequest(after: held)
    do {
      return try await carrier.directory(request)
    } catch {
      throw .unreachable
    }
  }

  /// A signed `directory-request` for the rosters after `held`'s head, under its version and epoch, issued at raw time.
  private func directoryRequest(after held: HeldRoster) throws(ClientFailure) -> Data {
    let signer = RosterKeySigner(
      id: identity.id, key: identity.key, fleetID: held.head.document.fleetID, clock: signingClock)
    do {
      return try signer.sign(
        .directoryRequest, body: DirectoryRequestBody(), rosterVersion: held.head.rosterVersion,
        epoch: held.highestEpochSeen, lifetime: Self.directoryRequestLifetime,
        audience: JobObjects.audience(for: .directoryRequest)
      ).encoded
    } catch {
      throw .signingFailed
    }
  }

  private func logAdoption(of roster: VerifiedRoster, from source: String) {
    logger.info(
      "roster_adopted",
      metadata: [
        "version": "\(roster.rosterVersion)", "epoch": "\(roster.document.epoch)",
        "content_hash": "\(roster.contentHash.lowercaseHex)", "source": "\(source)",
        "development": "\(roster.acceptedUnderDevelopmentKey)",
      ])
  }

  /// Logs a refused roster, at warning when a key the roster names made it; a fork at error.
  private func refused(_ rejection: RosterRejection, of encoded: Data, after head: VerifiedRoster) {
    let assessment = store.assess(rejection, of: encoded, after: head)
    var metadata: Logger.Metadata = ["reason": "\(rejection.reason)", "source": "directory"]
    if let detail = rejection.detail { metadata["detail"] = "\(detail)" }
    logger.log(
      level: assessment.raisesAlert ? .warning : .info, "roster_delivery_refused", metadata: metadata)
    if let fork = assessment.fork { logFork(fork) }
  }

  private func refused(
    _ rejection: RosterCheckpointRejection, of encoded: Data, checkpointOf head: VerifiedRoster
  ) {
    let assessment = store.assess(rejection, of: encoded, checkpointOf: head)
    logger.log(
      level: assessment.raisesAlert ? .warning : .info, "roster_checkpoint_delivery_refused",
      metadata: ["reason": "\(rejection.reason)", "source": "directory"])
    if let fork = assessment.fork { logFork(fork) }
  }

  private func logFork(_ fork: RosterFork) {
    logger.error(
      "roster_fork_detected",
      metadata: [
        "version": "\(fork.version)", "held": "\(fork.held.lowercaseHex)",
        "published": "\(fork.published?.lowercaseHex ?? "none")",
      ])
  }
}
