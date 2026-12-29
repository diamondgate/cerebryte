import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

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

  /// Suspended, revoked, expired or no longer listed: the node stops its runs as well as its claims. A key
  /// mismatch only stops claims: the roster still lists the node.
  var isOutOfService: Bool { self == .notActive || self == .notInRoster }
}

/// What the worker counted of the rosters delivered to it, by where they came from, until the metrics endpoint exports
/// them as `roster_adoptions_total{source}`, `roster_rejections_total{source,reason}` and
/// `roster_checkpoint_rejections_total{source,reason}`.
struct RosterCounters: Equatable, Sendable {
  var adoptions: [WorkerRosterSource: Int] = [:]
  /// By reason.
  var rejections: [WorkerRosterSource: [String: Int]] = [:]
  /// By reason.
  var checkpointRejections: [WorkerRosterSource: [String: Int]] = [:]
}

/// The roster the worker checks everything the coordinator relays against, taken only from rosters and
/// checkpoints it verifies itself (docs/spec/roster.md, "Persistence and catch-up"), and the verifier for it, rebuilt
/// with every roster adopted. Refusals are reported as every node reports them (docs/operations.md).
struct WorkerRoster {
  private let store: RosterStore
  private let identity: NodeIdentity
  private let replayStore: any ReplayStore
  private let clock: any VerifyingClock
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
    store: RosterStore, identity: NodeIdentity, replayStore: any ReplayStore, clock: any VerifyingClock,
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
  /// holds the roster it names, each counted and logged under `source`. Whether the head moved.
  mutating func receive(_ delivery: DeliveredRosters, from source: WorkerRosterSource = .heartbeat) -> Bool {
    let before = held?.head.contentHash
    var caughtUp = false
    for encoded in delivery.rosters {
      do {
        let adoption = try store.adopt(encoded, onto: held)
        guard adoption.adopted, let adopted = adoption.held else {
          // A repeat, which may be one another writer of the database stored past the roster held: caught up from
          // the store, once a delivery, as reading it verifies the whole chain again.
          if !caughtUp { catchUpFromStore() }
          caughtUp = true
          continue
        }
        counters.adoptions[source, default: 0] += 1
        logAdoption(of: adopted.head, from: source.rawValue)
        hold(adopted)
      } catch .roster(let rejection) {
        refused(rejection, of: encoded, from: source)
        break
      } catch {
        logger.warning("roster_store_unavailable", metadata: ["source": "\(source.rawValue)"])
        break
      }
    }
    if let checkpoint = delivery.checkpoint, let current = held,
      current.head.rosterVersion == delivery.rosterVersion
    {
      do {
        hold(try store.adoptCheckpoint(checkpoint, onto: current))
      } catch .checkpoint(let rejection) {
        refused(rejection, of: checkpoint, checkpointOf: current.head, from: source)
      } catch {
        logger.warning("roster_store_unavailable", metadata: ["source": "\(source.rawValue)"])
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
  func permitsClaims(at now: Int64) -> Bool { standing(at: now) == .active && isFresh(at: now) }

  /// Whether a checkpoint named the roster held within the bound the worker claims by, 24 hours, at `now`: the bound
  /// its session with the coordinator is held to as well. False with no roster.
  func isFresh(at now: Int64) -> Bool { held?.staleness.permits(.other, at: now) ?? false }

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

  /// Drops the checkpoint held when it was issued after `time` (docs/spec/time.md, "Quarantine"); the issue time
  /// of the one dropped.
  mutating func dropCheckpoint(issuedAfter time: Int64) throws(RosterStoreError) -> Int64? {
    guard let held, let dropped = try store.dropCheckpoint(issuedAfter: time) else { return nil }
    self.held = HeldRoster(head: held.head, checkpoint: nil)
    return dropped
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

  /// Holds the stored chain's head when it is newer than the roster held, logged as adopted from the store. The
  /// newest stored version is read first, so the whole chain is verified again only when it is ahead of the roster
  /// held. A store that can't be read, or a chain that fails, is logged and leaves the roster held as it is.
  private mutating func catchUpFromStore() {
    let heldVersion = Int64(clamping: held?.head.rosterVersion ?? 0)
    do {
      guard try store.storedHeadVersion() > heldVersion else { return }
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
    guard let stored = loaded.held, stored.head.rosterVersion > held?.head.rosterVersion ?? 0 else { return }
    if let refusal = loaded.checkpointRefusal {
      alerts(.rosterCheckpointRefused(reason: refusal.reason, source: .load))
    }
    logAdoption(of: stored.head, from: "store")
    hold(stored)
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

  private mutating func refused(
    _ rejection: RosterRejection, of encoded: Data, from source: WorkerRosterSource
  ) {
    counters.rejections[source, default: [:]][rejection.reason, default: 0] += 1
    var metadata: Logger.Metadata = ["reason": "\(rejection.reason)", "source": "\(source.rawValue)"]
    if let detail = rejection.detail { metadata["detail"] = "\(detail)" }
    logger.info("roster_delivery_refused", metadata: metadata)
    let assessment = store.assess(rejection, of: encoded, after: held?.head)
    let object = try? SignedObject(parsing: encoded)
    if assessment.raisesAlert, isFirstRaise(of: object) {
      let claimed = object.flatMap { try? JSONDecoder().decode(RosterDocument.self, from: $0.body) }
      alerts(.rosterRefused(reason: rejection.reason, claimedVersion: claimed?.version, source: source))
    }
    if let fork = assessment.fork { alerts(.rosterForkDetected(fork)) }
  }

  private mutating func refused(
    _ rejection: RosterCheckpointRejection, of encoded: Data, checkpointOf head: VerifiedRoster,
    from source: WorkerRosterSource
  ) {
    counters.checkpointRejections[source, default: [:]][rejection.reason, default: 0] += 1
    logger.info(
      "roster_checkpoint_delivery_refused",
      metadata: ["reason": "\(rejection.reason)", "source": "\(source.rawValue)"])
    let assessment = store.assess(rejection, of: encoded, checkpointOf: head)
    if assessment.raisesAlert, isFirstRaise(of: try? SignedObject(parsing: encoded)) {
      alerts(.rosterCheckpointRefused(reason: rejection.reason, source: source))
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
