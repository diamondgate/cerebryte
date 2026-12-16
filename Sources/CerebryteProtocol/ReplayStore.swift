import Foundation
import Synchronization

/// The verifier's clock. Injected so tests and simulations never sleep.
public protocol WallClock: Sendable {
  func now() -> Date
}

public struct SystemWallClock: WallClock {
  public init() {}
  public func now() -> Date { Date() }
}

/// Identifies a durable signed object for replay protection: its signer and signed unique id. Never signature
/// bytes, which are malleable (docs/protocol.md, "Design note: signature malleability").
public struct ReplayKey: Hashable, Sendable {
  public let signer: SignerReference
  public let uniqueID: UUID

  public init(signer: SignerReference, uniqueID: UUID) {
    self.signer = signer
    self.uniqueID = uniqueID
  }
}

/// Remembers accepted objects until they could no longer pass the freshness check (expiry plus clock
/// tolerance). Errors make the verifier refuse the object: replay protection fails closed.
public protocol ReplayStore: Sendable {
  /// Whether `key` is held at `now`.
  func contains(_ key: ReplayKey, at now: Date) throws -> Bool
  /// Records `key` until `retainUntil` inclusive. Returns false, recording nothing, if it is already held;
  /// the check and the insert are one atomic step.
  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool
}

/// A process-local ``ReplayStore``. Entries are lost on restart, so it suits tests and single-process tools;
/// nodes use a persistent store.
public final class InMemoryReplayStore: ReplayStore {
  private let entries = Mutex<[ReplayKey: Date]>([:])

  public init() {}

  /// Entries currently held, including any not yet pruned.
  public var count: Int { entries.withLock { $0.count } }

  public func contains(_ key: ReplayKey, at now: Date) -> Bool {
    entries.withLock { entries in entries[key].map { now <= $0 } ?? false }
  }

  public func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) -> Bool {
    entries.withLock { entries in
      entries = entries.filter { now <= $0.value }
      guard entries[key] == nil else { return false }
      entries[key] = retainUntil
      return true
    }
  }
}
