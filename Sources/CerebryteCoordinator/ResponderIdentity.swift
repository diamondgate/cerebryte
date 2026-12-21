import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import Synchronization

/// Why the coordinator cannot answer sessions now: the `reason` its `session_refused` line gives.
struct SessionUnavailable: Error, Equatable {
  /// `not_enrolled`, `key_unusable`, `store_unavailable`, or how the current roster lists the pinned identity
  /// (`identity_not_active`, `identity_key_mismatch`, `identity_not_listed`, `roster_unavailable`).
  let reason: String
}

/// The identity the coordinator answers sessions as (docs/spec/enrollment.md, "The coordinator"): the node id its
/// enrollment pinned, signing with the key `loadKey` loads, once that key is the one pinned; and only while the
/// current roster lists the id as current under that key. Anyone can ask, so asking costs no turn of the queue: the
/// standing is read from the roster held, the pin, which never changes once made, is kept once found and looked for
/// at most once a second until then, and a key that cannot sign as it stays unusable until the coordinator restarts.
final class ResponderIdentity: Sendable {
  typealias KeyLoader = @Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey

  private struct Loaded: Sendable {
    let pinned: CoordinatorIdentity
    let identity: SessionIdentity
  }

  private enum Held: Sendable {
    case unread
    /// No pin as of this second.
    case notEnrolled(checkedAt: Int64)
    case unusable
    case loaded(Loaded)
  }

  private let queue: JobQueue
  private let loadKey: KeyLoader?
  private let clock: any VerifyingClock
  private let held = Mutex(Held.unread)

  /// - Parameter loadKey: loads the key in the coordinator's state directory; nil for a coordinator that has none.
  init(queue: JobQueue, loadKey: KeyLoader?, clock: any VerifyingClock) {
    self.queue = queue
    self.loadKey = loadKey
    self.clock = clock
  }

  private var now: Int64 { wholeSeconds(clock.now()) }

  func current() async throws(SessionUnavailable) -> SessionIdentity {
    let loaded = try await load()
    let standing = CoordinatorStanding(
      of: loaded.pinned.nodeID, publicKey: loaded.pinned.publicKey, in: queue.heldRoster?.roster, at: now)
    guard standing == .current else { throw SessionUnavailable(reason: standing.rawValue) }
    return loaded.identity
  }

  private func load() async throws(SessionUnavailable) -> Loaded {
    let now = self.now
    switch held.withLock({ $0 }) {
    case .loaded(let loaded): return loaded
    case .unusable: throw SessionUnavailable(reason: "key_unusable")
    case .notEnrolled(let checkedAt) where checkedAt == now: throw SessionUnavailable(reason: "not_enrolled")
    case .unread, .notEnrolled: break
    }
    let pinned: CoordinatorIdentity?
    do {
      pinned = try await queue.coordinatorIdentity()
    } catch {
      throw SessionUnavailable(reason: "store_unavailable")
    }
    guard let pinned else {
      held.withLock { $0 = .notEnrolled(checkedAt: now) }
      throw SessionUnavailable(reason: "not_enrolled")
    }
    guard let key = try? loadKey?(pinned), key.publicKey.rawRepresentation == pinned.publicKey else {
      held.withLock { $0 = .unusable }
      throw SessionUnavailable(reason: "key_unusable")
    }
    let loaded = Loaded(pinned: pinned, identity: SessionIdentity(id: pinned.nodeID, key: key))
    held.withLock { $0 = .loaded(loaded) }
    return loaded
  }
}
