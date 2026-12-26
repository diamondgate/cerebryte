import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// The roster the client checks the coordinator against (docs/spec/session.md, "The initiator's roster"): the chain
/// from version 1 and the newest checkpoint, in `client.sqlite`, verified from `fleet-trust.json` and kept current
/// through the signed directory. It is fresh while a checkpoint for the roster held is within the compiled bound workers
/// apply to work without secrets, measured as they measure it, and the client opens no session past it.
public final class ClientRoster: SessionRoster {
  /// The work whose staleness bound the client holds itself to.
  static let boundingWork = WorkKind.other
  /// How long each directory request stays valid, as for every request answered at once.
  static let directoryRequestLifetime: Int64 = 120

  private let store: RosterStore
  private let identity: SessionIdentity
  private let clock: any VerifyingClock & SigningClock
  private let logger: Logger
  private let current: Mutex<HeldRoster>

  /// Loads the chain and checkpoint stored, re-verified from the trust file. A client holds a roster from the moment
  /// it enrolls; a chain that fails re-verification is an error, and the client does not start on it.
  public init(
    stateDirectory: String, database: Database, identity: SessionIdentity,
    clock: any VerifyingClock & SigningClock,
    logger: Logger
  ) throws(ClientRosterError) {
    let store = RosterStore(database: database, trust: try Self.trust(in: stateDirectory), clock: clock)
    let loaded = try Self.load(store)
    guard let held = loaded.held else { throw .noRoster }
    if let refusal = loaded.checkpointRefusal {
      logger.warning(
        "roster_checkpoint_refused", metadata: ["reason": "\(refusal.reason)", "source": "load"])
    }
    self.store = store
    self.identity = identity
    self.clock = clock
    self.logger = logger
    current = Mutex(held)
  }

  /// The roster and checkpoint held now.
  public var held: HeldRoster { current.withLock { $0 } }

  public func heldRoster() async -> HeldRoster? { held }

  /// Whether a checkpoint for the roster held is within the bound at `now`.
  public func isFresh(at now: Int64) -> Bool { held.staleness.permits(Self.boundingWork, at: now) }

  /// The roster held, once fresh: as it is when it is, or after asking the directory for newer rosters and a newer
  /// checkpoint. ``ClientFailure/rosterStale`` when it is still past the bound.
  public func fresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    if isFresh(at: wholeSeconds(clock.now())) { return held }
    try await refresh(through: carrier)
    guard isFresh(at: wholeSeconds(clock.now())) else { throw .rosterStale }
    return held
  }

  /// Asks the directory for the rosters after the newest held, each request signed by the client's key under that
  /// roster, until it holds the coordinator's current roster or the coordinator has nothing newer; adopts every roster
  /// and the checkpoint delivered that verify. A refusal that carries rosters, as for a client behind an epoch, is
  /// caught up from too. A request refused because the coordinator's roster changed under it is sent once more.
  /// Answers the roster held then.
  @discardableResult
  public func refresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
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

  /// Adopts the rosters delivered, in order, stopping at the first refused, then the checkpoint once the client holds
  /// the roster it names. Whether the roster or the checkpoint held moved.
  @discardableResult
  public func receive(_ delivery: DeliveredRosters) throws(ClientFailure) -> Bool {
    try current.withLock { (held: inout HeldRoster) throws(ClientFailure) -> Bool in
      let before = (head: held.head.contentHash, checkpoint: held.checkpoint?.issuedAt)
      held = try adopt(delivery, onto: held)
      return held.head.contentHash != before.head || held.checkpoint?.issuedAt != before.checkpoint
    }
  }

  private func adopt(_ delivery: DeliveredRosters, onto start: HeldRoster) throws(ClientFailure) -> HeldRoster
  {
    var held = start
    for encoded in delivery.rosters {
      do {
        let adoption = try store.adopt(encoded, onto: held)
        guard adoption.adopted, let adopted = adoption.held else { continue }
        held = adopted
        logAdoption(of: adopted.head)
      } catch .roster(let rejection) {
        refused(rejection, of: encoded, after: held.head)
        break
      } catch {
        throw .storeUnavailable
      }
    }
    guard let checkpoint = delivery.checkpoint, held.head.rosterVersion == delivery.rosterVersion else {
      return held
    }
    do {
      return try store.adoptCheckpoint(checkpoint, onto: held)
    } catch .checkpoint(let rejection) {
      refused(rejection, of: checkpoint, checkpointOf: held.head)
      return held
    } catch {
      throw .storeUnavailable
    }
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

  /// A signed `directory-request` for the rosters after `held`'s head, under its version and epoch.
  private func directoryRequest(after held: HeldRoster) throws(ClientFailure) -> Data {
    let signer = RosterKeySigner(
      id: identity.id, key: identity.key, fleetID: held.head.document.fleetID, clock: clock)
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

  private func logAdoption(of roster: VerifiedRoster) {
    logger.info(
      "roster_adopted",
      metadata: [
        "version": "\(roster.rosterVersion)", "epoch": "\(roster.document.epoch)",
        "content_hash": "\(roster.contentHash.lowercaseHex)", "source": "directory",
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

  private static func trust(in stateDirectory: String) throws(ClientRosterError) -> FleetTrust {
    do {
      return try FleetTrustFile.load(from: stateDirectory)
    } catch {
      throw .trust(error)
    }
  }

  private static func load(_ store: RosterStore) throws(ClientRosterError) -> RosterLoad {
    do {
      return try store.load()
    } catch {
      throw .chain(error)
    }
  }
}

/// Why the client's roster could not be loaded: the client does not start.
public enum ClientRosterError: Error, Equatable, Sendable {
  case trust(FleetTrustFileError)
  /// The stored chain failed re-verification, or could not be read.
  case chain(RosterLoadError)
  /// The database holds no roster: the client has not enrolled.
  case noRoster
}
