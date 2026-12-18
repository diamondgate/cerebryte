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
/// tolerance). Times compare as whole seconds, floored with ``wholeSeconds(_:)`` as the freshness check floors its
/// clock, so a record is held for as long as its object passes. A lapsed record is pruned only once it lapsed
/// more than the clock tolerance ago, so a clock stepped back within it cannot reopen the record. Errors make the verifier refuse the object: replay protection fails closed.
public protocol ReplayStore: Sendable {
  /// Whether `key` is held at `now`.
  func contains(_ key: ReplayKey, at now: Date) throws -> Bool
  /// Records `key` through the whole second of `retainUntil`: it is held while `now` is at most `retainUntil`,
  /// both floored to whole seconds. Returns false, recording nothing, if it is already held; the check and the
  /// insert are one atomic step.
  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool
}

/// A process-local ``ReplayStore``. Entries are lost on restart, so it suits tests and single-process tools;
/// nodes use a persistent store.
public final class InMemoryReplayStore: ReplayStore {
  /// The last whole second each key is held.
  private let entries = Mutex<[ReplayKey: Int64]>([:])

  public init() {}

  /// Entries currently held, including any not yet pruned.
  public var count: Int { entries.withLock { $0.count } }

  public func contains(_ key: ReplayKey, at now: Date) -> Bool {
    entries.withLock { entries in entries[key].map { wholeSeconds(now) <= $0 } ?? false }
  }

  public func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) -> Bool {
    entries.withLock { entries in
      let horizon = pruneHorizon(at: now)
      entries = entries.filter { horizon <= $0.value }
      if let held = entries[key], wholeSeconds(now) <= held { return false }
      entries[key] = wholeSeconds(retainUntil)
      return true
    }
  }
}

/// The second before which lapsed replay records may be pruned: the clock tolerance before `now`. A record pruned
/// at a clock that then steps back by up to the tolerance could no longer be held at the earlier clock either, so
/// the step cannot make a store accept an object again.
package func pruneHorizon(at now: Date) -> Int64 {
  let (horizon, overflow) = wholeSeconds(now).subtractingReportingOverflow(
    SignedObjectVerifier.clockTolerance)
  return overflow ? .min : horizon
}
