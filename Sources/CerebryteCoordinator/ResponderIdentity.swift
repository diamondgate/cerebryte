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
/// current roster lists the id as current under that key. The coordinator enrolls while it serves, so the identity
/// is looked for at each use until found; the pin never changes once made, so it is then kept.
final class ResponderIdentity: Sendable {
  typealias KeyLoader = @Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey

  private struct Loaded: Sendable {
    let pinned: CoordinatorIdentity
    let identity: SessionIdentity
  }

  private let queue: JobQueue
  private let loadKey: KeyLoader?
  private let loaded = Mutex<Loaded?>(nil)

  /// - Parameter loadKey: loads the key in the coordinator's state directory; nil for a coordinator that has none.
  init(queue: JobQueue, loadKey: KeyLoader?) {
    self.queue = queue
    self.loadKey = loadKey
  }

  func current() async throws(SessionUnavailable) -> SessionIdentity {
    let loaded: Loaded
    if let held = self.loaded.withLock({ $0 }) {
      loaded = held
    } else {
      loaded = try await load()
    }
    let standing = await queue.coordinatorStanding(of: loaded.pinned)
    guard standing == .current else { throw SessionUnavailable(reason: standing.rawValue) }
    return loaded.identity
  }

  private func load() async throws(SessionUnavailable) -> Loaded {
    let pinned: CoordinatorIdentity?
    do {
      pinned = try await queue.coordinatorIdentity()
    } catch {
      throw SessionUnavailable(reason: "store_unavailable")
    }
    guard let pinned else { throw SessionUnavailable(reason: "not_enrolled") }
    guard let key = try? loadKey?(pinned), key.publicKey.rawRepresentation == pinned.publicKey else {
      throw SessionUnavailable(reason: "key_unusable")
    }
    let loaded = Loaded(pinned: pinned, identity: SessionIdentity(id: pinned.nodeID, key: key))
    self.loaded.withLock { $0 = loaded }
    return loaded
  }
}
