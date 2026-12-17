import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// Rosters as a heartbeat reply, or a heartbeat refused after its signatures verified, carries them.
public struct DeliveredRosters: Equatable, Sendable {
  /// Exact signed rosters newer than the version the heartbeat was signed under, oldest first.
  public let rosters: [Data]
  /// The coordinator's current roster version.
  public let rosterVersion: UInt64
  /// The newest checkpoint naming the coordinator's current roster, exact bytes.
  public let checkpoint: Data?

  public init(rosters: [Data], rosterVersion: UInt64, checkpoint: Data?) {
    self.rosters = rosters
    self.rosterVersion = rosterVersion
    self.checkpoint = checkpoint
  }
}

/// Where this node stands in the roster the worker holds.
enum NodeStanding: Equatable, Sendable {
  case noRoster
  /// The roster lists no identity with the pinned node id.
  case notInRoster
  /// The roster lists the node id under another key than the one pinned with it.
  case keyMismatch
  /// Suspended, revoked or expired.
  case notActive
  case active

  /// Suspended, revoked, expired or no longer listed: the node stops its runs as well as its claims (Q11). A key
  /// mismatch only stops claims (decision A): the roster still lists the node.
  var isOutOfService: Bool { self == .notActive || self == .notInRoster }
}

/// What the worker counted of the rosters delivered to it, until the metrics endpoint exports them as
/// `roster_adoptions_total{source}`, `roster_rejections_total{source,reason}` and
/// `roster_checkpoint_rejections_total{source,reason}`, all with source `heartbeat`.
struct RosterCounters: Equatable, Sendable {
  var adoptions = 0
  /// By reason.
  var rejections: [String: Int] = [:]
  /// By reason.
  var checkpointRejections: [String: Int] = [:]
}

/// The roster the worker checks everything the coordinator relays against, taken only from rosters and
/// checkpoints it verifies itself (docs/spec/roster.md, "Persistence and catch-up"), and the verifier for it, rebuilt
/// with every roster adopted. Refusals are reported as every node reports them (docs/operations.md).
struct WorkerRoster {
  private let store: RosterStore
  private let identity: NodeIdentity
  private let replayStore: any ReplayStore
  private let clock: any WallClock
  private let alerts: @Sendable (WorkerAlert) -> Void
  private let logger: Logger

  private(set) var held: HeldRoster?
  /// The verifier for ``held``'s head; nil while no roster is held.
  private(set) var verifier: WorkerVerifier?
  private(set) var counters = RosterCounters()
  private var raisedRefusals = RecentContentHashes(capacity: 4096)
  private var staleBoundsRaised: Set<Int64> = []
  private var keyMismatchRaised: Set<Data> = []

  init(
    store: RosterStore, identity: NodeIdentity, replayStore: any ReplayStore, clock: any WallClock,
    alerts: @escaping @Sendable (WorkerAlert) -> Void, logger: Logger
  ) {
    self.store = store
    self.identity = identity
    self.replayStore = replayStore
    self.clock = clock
    self.alerts = alerts
    self.logger = logger
  }

  /// Loads the stored chain; a chain that fails re-verification is an error, and the worker does not start.
  mutating func load() throws(RosterLoadError) {
    let loaded = try store.load()
    if let refusal = loaded.checkpointRefusal {
      alerts(.rosterCheckpointRefused(reason: refusal.reason, source: .load))
    }
    hold(loaded.held)
  }

  /// Adopts the rosters delivered, in order, stopping at the first refused, then the checkpoint once the worker
  /// holds the roster it names. Whether the head moved.
  mutating func receive(_ delivery: DeliveredRosters) -> Bool {
    let before = held?.head.contentHash
    for encoded in delivery.rosters {
      do {
        let adoption = try store.adopt(encoded, onto: held)
        guard adoption.adopted, let adopted = adoption.held else { continue }
        counters.adoptions += 1
        logAdoption(of: adopted.head)
        hold(adopted)
      } catch .roster(let rejection) {
        refused(rejection, of: encoded)
        break
      } catch {
        logger.warning("roster_store_unavailable", metadata: ["source": "heartbeat"])
        break
      }
    }
    if let checkpoint = delivery.checkpoint, let current = held,
      current.head.rosterVersion == delivery.rosterVersion
    {
      do {
        hold(try store.adoptCheckpoint(checkpoint, onto: current))
      } catch .checkpoint(let rejection) {
        refused(rejection, of: checkpoint, checkpointOf: current.head)
      } catch {
        logger.warning("roster_store_unavailable", metadata: ["source": "heartbeat"])
      }
    }
    return held?.head.contentHash != before
  }

  func standing(at now: Int64) -> NodeStanding {
    guard let head = held?.head else { return .noRoster }
    guard let listed = head.document.identities.first(where: { $0.id == identity.nodeID }) else {
      return .notInRoster
    }
    guard listed.identityKey.publicKey == identity.publicKey.rawRepresentation else { return .keyMismatch }
    return isActive(identity.nodeID, at: now) ? .active : .notActive
  }

  /// Whether the roster held lists `id` active and unexpired at `now`; false with no roster.
  func isActive(_ id: String, at now: Int64) -> Bool {
    guard let entry = held?.head.entry(for: .rosterKey(id)), entry.isActive else { return false }
    return entry.expiresAt.map { now <= $0 } ?? true
  }

  /// Whether the worker may claim work: it stands active in a roster a checkpoint named within 24 hours.
  func permitsClaims(at now: Int64) -> Bool {
    guard let held, standing(at: now) == .active else { return false }
    return held.staleness.permits(.other, at: now)
  }

  /// Raises each staleness bound the roster has newly gone past; one the roster is back within can be raised
  /// again.
  mutating func raiseStaleness(at now: Int64) {
    guard let held else { return }
    let staleness = held.staleness
    for work in [WorkKind.secretBearing, .other] {
      let bound = staleness.bound(for: work)
      if staleness.permits(work, at: now) {
        staleBoundsRaised.remove(bound)
      } else if staleBoundsRaised.insert(bound).inserted {
        alerts(.rosterStale(ageSeconds: staleness.age(at: now), boundSeconds: bound))
      }
    }
  }

  private mutating func hold(_ newer: HeldRoster?) {
    let headChanged = newer?.head.contentHash != held?.head.contentHash
    held = newer
    guard headChanged, let newer else { return }
    verifier = WorkerVerifier(
      roster: newer.head, highestEpochSeen: newer.highestEpochSeen, node: identity.nodeID, clock: clock,
      replayStore: replayStore)
    if standing(at: wholeSeconds(clock.now())) == .keyMismatch,
      keyMismatchRaised.insert(newer.head.contentHash).inserted
    {
      alerts(.identityKeyMismatch(rosterVersion: newer.head.rosterVersion))
    }
  }

  private func logAdoption(of roster: VerifiedRoster) {
    logger.info(
      "roster_adopted",
      metadata: [
        "version": "\(roster.rosterVersion)", "epoch": "\(roster.document.epoch)",
        "content_hash": "\(roster.contentHash.lowercaseHex)", "source": "heartbeat",
        "development": "\(roster.acceptedUnderDevelopmentKey)",
      ])
  }

  private mutating func refused(_ rejection: RosterRejection, of encoded: Data) {
    counters.rejections[rejection.reason, default: 0] += 1
    logger.info(
      "roster_delivery_refused", metadata: ["reason": "\(rejection.reason)", "source": "heartbeat"])
    let assessment = store.assess(rejection, of: encoded, after: held?.head)
    let object = try? SignedObject(parsing: encoded)
    if assessment.raisesAlert, isFirstRaise(of: object) {
      let claimed = object.flatMap { try? JSONDecoder().decode(RosterDocument.self, from: $0.body) }
      alerts(.rosterRefused(reason: rejection.reason, claimedVersion: claimed?.version))
    }
    if let fork = assessment.fork { alerts(.rosterForkDetected(fork)) }
  }

  private mutating func refused(
    _ rejection: RosterCheckpointRejection, of encoded: Data, checkpointOf head: VerifiedRoster
  ) {
    counters.checkpointRejections[rejection.reason, default: 0] += 1
    logger.info(
      "roster_checkpoint_delivery_refused",
      metadata: ["reason": "\(rejection.reason)", "source": "heartbeat"])
    let assessment = store.assess(rejection, of: encoded, checkpointOf: head)
    if assessment.raisesAlert, isFirstRaise(of: try? SignedObject(parsing: encoded)) {
      alerts(.rosterCheckpointRefused(reason: rejection.reason, source: .heartbeat))
    }
    if let fork = assessment.fork { alerts(.rosterForkDetected(fork)) }
  }

  /// Whether a refusal of `object` is raised now: not when the same object, by content hash, already was.
  private mutating func isFirstRaise(of object: SignedObject?) -> Bool {
    guard let object else { return true }
    return raisedRefusals.insert(object.contentHash)
  }
}

extension WorkerAlert {
  static func rosterForkDetected(_ fork: RosterFork) -> WorkerAlert {
    .rosterForkDetected(
      version: fork.version, held: fork.held.lowercaseHex, published: fork.published?.lowercaseHex ?? "none")
  }
}
