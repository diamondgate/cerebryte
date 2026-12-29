import CerebryteProtocol
import Foundation

/// The roster chain a node holds, from version 1, and the newest checkpoint, in a state database with the
/// `roster` component (docs/spec/roster.md, "Persistence and catch-up"). The coordinator and workers
/// use the same store.
///
/// Every roster is kept for the life of the database, exact bytes, because a node catching up needs the chain
/// from version 1. A roster's replay record and its row are written in one transaction, so a crash never spends
/// a roster that was not stored. The triggers guard against mistakes, not against a tamperer: tampering is
/// caught when the chain is re-verified at load.
public struct RosterStore: Sendable {
  public static let migrations = [
    Migration(
      component: "roster", version: 1,
      sql: """
        CREATE TABLE rosters (
          version       INTEGER PRIMARY KEY CHECK (version > 0),
          content_hash  BLOB    NOT NULL UNIQUE CHECK (length(content_hash) = 32),
          previous_hash BLOB    CHECK (previous_hash IS NULL OR length(previous_hash) = 32),
          epoch         INTEGER NOT NULL CHECK (epoch >= 0),
          issued_at     INTEGER NOT NULL,
          development   INTEGER NOT NULL CHECK (development IN (0, 1)),
          object        BLOB    NOT NULL,
          accepted_at   INTEGER NOT NULL,
          CHECK ((version = 1) = (previous_hash IS NULL))
        ) STRICT;

        CREATE TRIGGER rosters_chain BEFORE INSERT ON rosters
        WHEN NEW.previous_hash IS NOT (SELECT content_hash FROM rosters ORDER BY version DESC LIMIT 1)
          OR NEW.version <= coalesce((SELECT max(version) FROM rosters), 0)
        BEGIN SELECT RAISE(ABORT, 'a roster replaces the current roster'); END;

        CREATE TRIGGER rosters_no_update BEFORE UPDATE ON rosters
        BEGIN SELECT RAISE(ABORT, 'rosters is append-only'); END;

        CREATE TRIGGER rosters_no_delete BEFORE DELETE ON rosters
        BEGIN SELECT RAISE(ABORT, 'rosters is append-only'); END;

        CREATE TABLE roster_checkpoint (
          slot           INTEGER PRIMARY KEY CHECK (slot = 1),
          roster_version INTEGER NOT NULL REFERENCES rosters (version),
          issued_at      INTEGER NOT NULL,
          object         BLOB    NOT NULL,
          accepted_at    INTEGER NOT NULL
        ) STRICT;
        """),
    // A replace deletes the row it conflicts with without firing the delete trigger. The chain already refuses a
    // version held; a roster with a stored content hash under the next version would chain, so both keys are refused.
    Migration(
      component: "roster", version: 2,
      sql: """
        CREATE TRIGGER rosters_no_replace BEFORE INSERT ON rosters
        WHEN EXISTS (SELECT 1 FROM rosters WHERE version = NEW.version)
          OR EXISTS (SELECT 1 FROM rosters WHERE content_hash = NEW.content_hash)
        BEGIN SELECT RAISE(ABORT, 'rosters is append-only'); END;
        """),
  ]

  private let database: Database
  private let rosterVerifier: RosterVerifier
  private let checkpointVerifier: RosterCheckpointVerifier
  private let clock: any VerifyingClock
  private let storeFailed: @Sendable (any Error) -> Void

  /// - Parameter storeFailed: told of the error behind each ``RosterStoreError/storeUnavailable`` before it is thrown.
  public init(
    database: Database, trust: FleetTrust, clock: any VerifyingClock,
    storeFailed: @escaping @Sendable (any Error) -> Void = { _ in }
  ) {
    let replayStore = SQLiteReplayStore(database: database)
    self.database = database
    self.rosterVerifier = trust.rosterVerifier(clock: clock, replayStore: replayStore)
    self.checkpointVerifier = trust.checkpointVerifier(clock: clock, replayStore: replayStore)
    self.clock = clock
    self.storeFailed = storeFailed
  }

  // MARK: Load

  /// Re-verifies the stored chain from version 1 against the trust this store was made with, then the stored
  /// checkpoint against the head. Nil when no roster is stored yet. A roster that fails is an error naming it:
  /// the node does not start on it.
  public func load() throws(RosterLoadError) -> RosterLoad {
    let rows: [StoredRoster]
    let slot: StoredCheckpoint?
    do {
      (rows, slot) = try database.withConnection { connection in
        (try Self.storedRosters(in: connection), try Self.storedCheckpoint(in: connection))
      }
    } catch {
      throw RosterLoadError(version: nil, reason: .unreadable)
    }
    guard let head = try Self.verifiedChain(rows, after: nil, by: rosterVerifier) else {
      return RosterLoad(held: nil, chainLength: 0, checkpointRefusal: nil)
    }
    var checkpoint: VerifiedCheckpoint?
    var refusal: RosterCheckpointRejection?
    // One naming an older roster is simply not current: the node adopted a roster after it.
    if let slot, slot.rosterVersion >= Int64(clamping: head.rosterVersion) {
      do {
        checkpoint = try checkpointVerifier.reverify(slot.object, current: head)
      } catch {
        refusal = error
      }
    }
    return RosterLoad(
      held: HeldRoster(head: head, checkpoint: checkpoint), chainLength: rows.count,
      checkpointRefusal: refusal)
  }

  // MARK: Rosters

  /// Every check of `encoded` as the successor of `head`, recording nothing. Runs outside any transaction.
  public func check(_ encoded: Data, after head: VerifiedRoster?) throws(RosterRejection) -> CheckedRoster {
    try rosterVerifier.check(encoded, current: head, highestEpochSeen: head?.document.epoch ?? 0)
  }

  /// Whether a refusal by ``check(_:after:)`` came after the object's signatures verified
  /// (``RosterVerifier/refusalFollowsSignatures(_:of:after:)``).
  public func refusalFollowsSignatures(
    _ rejection: RosterRejection, of encoded: Data, after head: VerifiedRoster?
  ) -> Bool {
    rosterVerifier.refusalFollowsSignatures(rejection, of: encoded, after: head)
  }

  /// Records `checked` against replay and stores it, inside the caller's transaction on `connection`, so both
  /// commit or neither does. Throws ``RosterRejection`` or a storage error.
  public func adopt(_ checked: CheckedRoster, in connection: Connection, at now: Int64) throws
    -> VerifiedRoster
  {
    let roster = try rosterVerifier.commit(checked) { key, retainUntil, at in
      try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
    }
    try Self.insert(roster, acceptedAt: now, in: connection)
    return roster
  }

  /// Adopts `encoded` as the successor of what `held` holds, in its own transaction: for a node that keeps
  /// nothing else in the same transaction. A roster already stored, byte for byte, is a repeat and changes
  /// nothing.
  public func adopt(_ encoded: Data, onto held: HeldRoster?) throws(RosterStoreError) -> RosterAdoption {
    if try isStored(encoded) { return RosterAdoption(held: held, adopted: false) }
    let checked: CheckedRoster
    do {
      checked = try check(encoded, after: held?.head)
    } catch {
      throw .roster(error)
    }
    let now = wholeSeconds(clock.now())
    let roster = try write { connection in try adopt(checked, in: connection, at: now) }
    return RosterAdoption(held: HeldRoster(head: roster, checkpoint: nil), adopted: true)
  }

  /// Adopts `rosters` in order, as a heartbeat reply carries them. Stops at the first refusal and keeps those
  /// adopted before it.
  public func adopt(sequence rosters: [Data], onto held: HeldRoster?) -> RosterSequenceAdoption {
    var current = held
    for (index, encoded) in rosters.enumerated() {
      do {
        current = try adopt(encoded, onto: current).held
      } catch {
        return RosterSequenceAdoption(held: current, refusal: (index, error))
      }
    }
    return RosterSequenceAdoption(held: current, refusal: nil)
  }

  /// The version of the newest roster stored, read without verifying the chain; 0 with none.
  public func storedHeadVersion() throws(RosterStoreError) -> Int64 {
    do {
      return try database.withConnection { connection in
        try connection.scalarInteger("SELECT coalesce(max(version), 0) FROM rosters") ?? 0
      }
    } catch {
      storeFailed(error)
      throw .storeUnavailable
    }
  }

  /// Whether `encoded` is stored, byte for byte. A copy with other signature bytes is checked like any new
  /// object, so nothing is answered for signatures that were never verified.
  public func isStored(_ encoded: Data) throws(RosterStoreError) -> Bool {
    do {
      return try database.withConnection { connection in try Self.stores(encoded, in: connection) }
    } catch {
      storeFailed(error)
      throw .storeUnavailable
    }
  }

  public static func stores(_ encoded: Data, in connection: Connection) throws -> Bool {
    guard let object = try? SignedObject(parsing: encoded) else { return false }
    return try connection.row(
      "SELECT object FROM rosters WHERE content_hash = ?1", [.blob(object.contentHash)]
    ) {
      try $0.blob(0)
    } == encoded
  }

  /// The content hash of the stored roster at `version`, if any.
  public static func contentHash(ofVersion version: UInt64, in connection: Connection) throws -> Data? {
    try connection.row(
      "SELECT content_hash FROM rosters WHERE version = ?1", [.integer(Int64(clamping: version))]
    ) { try $0.blob(0) }
  }

  /// Whether a stored roster has this content hash.
  public static func storesRoster(contentHash: Data, in connection: Connection) throws -> Bool {
    try connection.row("SELECT 1 FROM rosters WHERE content_hash = ?1", [.blob(contentHash)]) { _ in true }
      ?? false
  }

  /// What a genuine checkpoint of the stored roster at `version` would have to agree with; nil when no roster
  /// is stored at `version`.
  public static func checkpointFacts(ofVersion version: UInt64, in connection: Connection) throws
    -> CheckpointFacts?
  {
    guard
      let (contentHash, epoch, object) = try connection.row(
        "SELECT content_hash, epoch, object FROM rosters WHERE version = ?1",
        [.integer(Int64(clamping: version))],
        { (try $0.blob(0), try $0.integer(1), try $0.blob(2)) })
    else { return nil }
    let document = try JSONDecoder().decode(RosterDocument.self, from: try SignedObject(parsing: object).body)
    let successorIssuedAt = try connection.row(
      "SELECT issued_at FROM rosters WHERE version = ?1", [.integer(Int64(clamping: version &+ 1))]
    ) { try $0.integer(0) }
    return CheckpointFacts(
      contentHash: contentHash, epoch: UInt64(clamping: epoch), vaultNodes: Set(document.vaultNodes),
      successorIssuedAt: successorIssuedAt)
  }

  /// Stored rosters above `version`, exact bytes, oldest first, while their total size stays within `budget`
  /// bytes; always at least one when any is newer, however large.
  public static func rosters(after version: UInt64, budget: Int, in connection: Connection) throws -> [Data] {
    let after = Int64(clamping: version)
    let sizes = try connection.rows(
      "SELECT version, length(object) FROM rosters WHERE version > ?1 ORDER BY version", [.integer(after)]
    ) { (version: try $0.integer(0), size: try $0.integer(1)) }
    var through: Int64?
    var used: Int64 = 0
    for row in sizes {
      guard through == nil || used + row.size <= budget else { break }
      used += row.size
      through = row.version
    }
    guard let through else { return [] }
    return try connection.rows(
      "SELECT object FROM rosters WHERE version > ?1 AND version <= ?2 ORDER BY version",
      [.integer(after), .integer(through)]
    ) { try $0.blob(0) }
  }

  // MARK: Checkpoints

  /// Every check of `encoded` as a checkpoint of `head`, recording nothing. Runs outside any transaction.
  public func checkCheckpoint(
    _ encoded: Data, of head: VerifiedRoster
  ) throws(RosterCheckpointRejection) -> CheckedCheckpoint {
    try checkpointVerifier.check(encoded, current: head, highestEpochSeen: head.document.epoch)
  }

  /// Whether a refusal by ``checkCheckpoint(_:of:)`` came after the object's signature verified
  /// (``RosterCheckpointVerifier/refusalFollowsSignatures(_:of:current:)``).
  public func refusalFollowsSignatures(
    _ rejection: RosterCheckpointRejection, of encoded: Data, checkpointOf head: VerifiedRoster
  ) -> Bool {
    checkpointVerifier.refusalFollowsSignatures(rejection, of: encoded, current: head)
  }

  /// Records `checked` against replay and keeps it if it supersedes the stored checkpoint, inside the
  /// caller's transaction. Throws ``RosterCheckpointRejection`` or a storage error.
  public func adoptCheckpoint(
    _ checked: CheckedCheckpoint, in connection: Connection, at now: Int64
  ) throws -> CheckpointAdoption {
    let checkpoint = try checkpointVerifier.commit(checked) { key, retainUntil, at in
      try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
    }
    return CheckpointAdoption(
      checkpoint: checkpoint, kept: try Self.keep(checkpoint, acceptedAt: now, in: connection))
  }

  /// Adopts a checkpoint of `held`'s head in its own transaction. The stored checkpoint again, byte for byte,
  /// is a repeat and changes nothing, unless it is not the one held: stored by another writer of the database, or by
  /// a write that committed but reported failure. That one is held once it verifies again against the head, as the
  /// load at start verifies it, and supersedes the one held.
  public func adoptCheckpoint(_ encoded: Data, onto held: HeldRoster) throws(RosterStoreError) -> HeldRoster {
    // Every reply carries the newest checkpoint, expired or not, until a newer one.
    if let stored = try storedCheckpoint(), stored.object == encoded {
      // One naming an older roster is simply not current, as at start: the node adopted a roster after it.
      guard held.checkpoint?.encoded != encoded,
        stored.rosterVersion >= Int64(clamping: held.head.rosterVersion)
      else { return held }
      let verified: VerifiedCheckpoint
      do {
        verified = try checkpointVerifier.reverify(encoded, current: held.head)
      } catch {
        throw .checkpoint(error)
      }
      return verified.supersedes(held.checkpoint) ? HeldRoster(head: held.head, checkpoint: verified) : held
    }
    let checked: CheckedCheckpoint
    do {
      checked = try checkCheckpoint(encoded, of: held.head)
    } catch {
      throw .checkpoint(error)
    }
    let now = wholeSeconds(clock.now())
    let adoption = try write { connection in try adoptCheckpoint(checked, in: connection, at: now) }
    return adoption.kept ? HeldRoster(head: held.head, checkpoint: adoption.checkpoint) : held
  }

  /// Drops the stored checkpoint when it was issued after `time`, in its own transaction: after a clock reset, one
  /// dated ahead of the new time would keep a newer genuine one out (docs/spec/time.md, "Quarantine"). Returns
  /// the issue time of the one dropped.
  public func dropCheckpoint(issuedAfter time: Int64) throws(RosterStoreError) -> Int64? {
    try write { connection in try Self.dropCheckpoint(issuedAfter: time, in: connection) }
  }

  /// ``dropCheckpoint(issuedAfter:)`` inside the caller's transaction on `connection`.
  public static func dropCheckpoint(issuedAfter time: Int64, in connection: Connection) throws -> Int64? {
    guard let stored = try storedCheckpoint(in: connection), stored.issuedAt > time else { return nil }
    try connection.run("DELETE FROM roster_checkpoint WHERE slot = 1")
    return stored.issuedAt
  }

  /// The stored checkpoint's row, if any.
  private func storedCheckpoint() throws(RosterStoreError) -> StoredCheckpoint? {
    do {
      return try database.withConnection { connection in try Self.storedCheckpoint(in: connection) }
    } catch {
      storeFailed(error)
      throw .storeUnavailable
    }
  }

  /// Whether `encoded` is the stored checkpoint, byte for byte.
  public func isStoredCheckpoint(_ encoded: Data) throws(RosterStoreError) -> Bool {
    do {
      return try database.withConnection { connection in
        try Self.storedCheckpoint(in: connection)?.object == encoded
      }
    } catch {
      storeFailed(error)
      throw .storeUnavailable
    }
  }

  // MARK: Restore

  /// The live database's rosters and checkpoint, read before a restore replaces it; nil when it has no
  /// roster tables.
  static func carriable(from connection: Connection) throws -> CarriableRosters? {
    guard try hasRosterTables(connection) else { return nil }
    return CarriableRosters(
      rosters: try storedRosters(in: connection), checkpoint: try storedCheckpoint(in: connection))
  }

  /// Carries `live`'s rosters newer than the restored chain's head into the restored database, then its
  /// checkpoint if it names the new head and is newer than the restored one, so a restore never moves a
  /// node's roster backwards. Only rosters that re-verify as successors are carried; carrying stops at the
  /// first that does not. Inside the restore's transaction.
  static func carry(
    _ live: CarriableRosters, into connection: Connection, trust: FleetTrust, at now: Int64
  ) throws -> RosterCarry {
    guard !live.rosters.isEmpty else {
      return RosterCarry(versions: [], checkpointCarried: false, stopped: nil)
    }
    guard try hasRosterTables(connection) else { throw StorageError.restoreWouldDropRosters }
    let clock = FixedWallClock(seconds: now)
    // Re-verification consults neither the replay store nor the clock's rules.
    let rosterVerifier = trust.rosterVerifier(clock: clock, replayStore: InMemoryReplayStore())
    var head: VerifiedRoster?
    do {
      head = try verifiedChain(storedRosters(in: connection), after: nil, by: rosterVerifier)
    } catch let error as RosterLoadError {
      throw StorageError.restoredRosterChainRefused(error)
    }
    var carried: [UInt64] = []
    var stopped: RosterLoadError?
    for row in live.rosters where row.version > head?.rosterVersion ?? 0 {
      let next: VerifiedRoster?
      do {
        next = try verifiedChain([row], after: head, by: rosterVerifier)
      } catch {
        stopped = error
        break
      }
      guard let next else { break }
      try insert(next, acceptedAt: row.acceptedAt, in: connection)
      head = next
      carried.append(row.version)
    }
    var checkpointCarried = false
    if let head, let stored = live.checkpoint,
      let checkpoint = try? trust.checkpointVerifier(clock: clock, replayStore: InMemoryReplayStore())
        .reverify(stored.object, current: head)
    {
      checkpointCarried = try keep(checkpoint, acceptedAt: stored.acceptedAt, in: connection)
    }
    return RosterCarry(versions: carried, checkpointCarried: checkpointCarried, stopped: stopped)
  }

  /// The replay keys of `live`'s rosters and checkpoint that the restored database does not hold, byte for
  /// byte, once carried: a restore must not keep them spent, or the genuine objects could not be published
  /// again for as long as their records last. The chain rule alone refuses a roster already held or out of
  /// order, and a checkpoint of a roster not held. Inside the restore's transaction, after the carry.
  static func uncarriedReplayKeys(
    of live: CarriableRosters, in connection: Connection
  ) throws -> Set<ReplayHold.Key> {
    var keys: Set<ReplayHold.Key> = []
    for row in live.rosters where try !stores(row.object, in: connection) {
      if let header = try? SignedObject(parsing: row.object).header { keys.insert(ReplayHold.Key(header)) }
    }
    if let stored = live.checkpoint, try storedCheckpoint(in: connection)?.object != stored.object,
      let header = try? SignedObject(parsing: stored.object).header
    {
      keys.insert(ReplayHold.Key(header))
    }
    return keys
  }

  // MARK: Rows

  /// Re-verifies `rows` in order as successors of `head`, checking each row's columns against its bytes.
  static func verifiedChain(
    _ rows: [StoredRoster], after head: VerifiedRoster?, by verifier: RosterVerifier
  ) throws(RosterLoadError) -> VerifiedRoster? {
    var head = head
    for row in rows {
      let roster: VerifiedRoster
      do {
        roster = try verifier.reverify(row.object, current: head)
      } catch {
        throw RosterLoadError(version: row.version, reason: .refused(error))
      }
      guard row.agrees(with: roster) else {
        throw RosterLoadError(version: row.version, reason: .columnsDisagree)
      }
      head = roster
    }
    return head
  }

  private static func insert(_ roster: VerifiedRoster, acceptedAt: Int64, in connection: Connection) throws {
    try connection.run(
      """
      INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
      """, .integer(Int64(clamping: roster.rosterVersion)), .blob(roster.contentHash),
      roster.document.previousHash.map(SQLiteValue.blob) ?? .null,
      .integer(Int64(clamping: roster.document.epoch)), .integer(roster.issuedAt),
      .integer(roster.acceptedUnderDevelopmentKey ? 1 : 0), .blob(roster.encoded), .integer(acceptedAt))
  }

  /// Stores `checkpoint` unless the stored one is as new or newer; whether it was stored.
  private static func keep(
    _ checkpoint: VerifiedCheckpoint, acceptedAt: Int64, in connection: Connection
  ) throws -> Bool {
    if let stored = try storedCheckpoint(in: connection),
      !checkpoint.supersedes(
        heldRosterVersion: UInt64(clamping: stored.rosterVersion), heldIssuedAt: stored.issuedAt)
    {
      return false
    }
    try connection.run(
      """
      INSERT INTO roster_checkpoint (slot, roster_version, issued_at, object, accepted_at) VALUES (1, ?1, ?2, ?3, ?4)
      ON CONFLICT (slot) DO UPDATE SET roster_version = excluded.roster_version,
        issued_at = excluded.issued_at, object = excluded.object, accepted_at = excluded.accepted_at
      """, .integer(Int64(clamping: checkpoint.rosterVersion)), .integer(checkpoint.issuedAt),
      .blob(checkpoint.encoded), .integer(acceptedAt))
    return true
  }

  private static func hasRosterTables(_ connection: Connection) throws -> Bool {
    try connection.row("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'rosters'") { _ in true }
      ?? false
  }

  static func storedRosters(in connection: Connection) throws -> [StoredRoster] {
    try connection.rows(
      """
      SELECT version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at
      FROM rosters ORDER BY version
      """
    ) { row in
      StoredRoster(
        version: UInt64(clamping: try row.integer(0)), contentHash: try row.blob(1),
        previousHash: try row.optionalBlob(2), epoch: try row.integer(3), issuedAt: try row.integer(4),
        development: try row.integer(5), object: try row.blob(6), acceptedAt: try row.integer(7))
    }
  }

  static func storedCheckpoint(in connection: Connection) throws -> StoredCheckpoint? {
    try connection.row(
      "SELECT roster_version, issued_at, object, accepted_at FROM roster_checkpoint WHERE slot = 1"
    ) { row in
      StoredCheckpoint(
        rosterVersion: try row.integer(0), issuedAt: try row.integer(1), object: try row.blob(2),
        acceptedAt: try row.integer(3))
    }
  }

  /// A read on the store's database, outside any transaction.
  func read<T: Sendable>(_ body: (Connection) throws -> T) throws -> T {
    try database.withConnection { connection in try body(connection) }
  }

  /// Work in one transaction; a refusal passes through, anything else is the store's.
  private func write<T: Sendable>(_ body: (Connection) throws -> T) throws(RosterStoreError) -> T {
    do {
      return try database.withConnection { connection in try connection.transaction { try body(connection) } }
    } catch let rejection as RosterRejection {
      throw .roster(rejection)
    } catch let rejection as RosterCheckpointRejection {
      throw .checkpoint(rejection)
    } catch {
      storeFailed(error)
      throw .storeUnavailable
    }
  }
}

/// The roster a node holds: the head of its chain, and the newest checkpoint naming it, if any.
public struct HeldRoster: Sendable {
  public let head: VerifiedRoster
  /// Only a checkpoint naming ``head``.
  public let checkpoint: VerifiedCheckpoint?

  public init(head: VerifiedRoster, checkpoint: VerifiedCheckpoint?) {
    self.head = head
    self.checkpoint = checkpoint.flatMap { $0.rosterHash == head.contentHash ? $0 : nil }
  }

  /// Only rosters raise it, so it is the head's epoch.
  public var highestEpochSeen: UInt64 { head.document.epoch }
  public var staleness: RosterStaleness { RosterStaleness(roster: head, checkpoint: checkpoint) }
}

/// What loading the store found.
public struct RosterLoad: Sendable {
  /// Nil when no roster is stored yet.
  public let held: HeldRoster?
  public let chainLength: Int
  /// Why the stored checkpoint, which names the head or a roster after it, does not count: tampering, or rows
  /// removed from the end of the chain. The node is then stale, which fails safe.
  public let checkpointRefusal: RosterCheckpointRejection?
}

/// The result of adopting one roster: what the node holds after it, and whether it was new.
public struct RosterAdoption: Sendable {
  public let held: HeldRoster?
  /// False for a roster already stored.
  public let adopted: Bool
}

public struct RosterSequenceAdoption: Sendable {
  public let held: HeldRoster?
  /// The position of the first roster refused, and why; nil when every one was adopted or held.
  public let refusal: (index: Int, error: RosterStoreError)?
}

public struct CheckpointAdoption: Sendable {
  public let checkpoint: VerifiedCheckpoint
  /// False when the stored checkpoint is newer and stays.
  public let kept: Bool
}

/// What a restore carried forward from the database it replaced.
public struct RosterCarry: Equatable, Sendable {
  /// Roster versions carried, oldest first.
  public let versions: [UInt64]
  public let checkpointCarried: Bool
  /// The first newer roster that did not re-verify, where carrying stopped: it and those after it must be
  /// published again.
  public let stopped: RosterLoadError?
}

struct CarriableRosters {
  let rosters: [StoredRoster]
  let checkpoint: StoredCheckpoint?
}

/// The restore's own time. Re-verification applies no clock rule, but a verifier needs a clock.
private struct FixedWallClock: VerifyingClock {
  let seconds: Int64
  func now() -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}

public enum RosterStoreError: Error, Equatable, Sendable {
  case roster(RosterRejection)
  case checkpoint(RosterCheckpointRejection)
  case storeUnavailable
}

/// Why a stored roster chain could not be loaded. Not a wire reason: the node refuses to start on it.
public struct RosterLoadError: Error, Equatable, Sendable, CustomStringConvertible {
  public enum Reason: Equatable, Sendable {
    /// The stored roster failed re-verification.
    case refused(RosterRejection)
    /// A stored column disagrees with what the roster's own bytes say.
    case columnsDisagree
    /// The store could not be read.
    case unreadable
  }

  /// The stored roster that failed; nil when the store could not be read.
  public let version: UInt64?
  public let reason: Reason

  package init(version: UInt64?, reason: Reason) {
    self.version = version
    self.reason = reason
  }

  /// A stable token for the reason: a roster rejection reason, `stored_columns_disagree` or
  /// `store_unreadable`.
  public var token: String {
    switch reason {
    case .refused(let rejection): rejection.reason
    case .columnsDisagree: "stored_columns_disagree"
    case .unreadable: "store_unreadable"
    }
  }

  public var description: String {
    var text = version.map { "roster version \($0): \(token)" } ?? token
    if case .refused(let rejection) = reason, let detail = rejection.detail { text += " (\(detail))" }
    return text
  }
}

/// A stored roster as a checkpoint of it sees it.
public struct CheckpointFacts: Equatable, Sendable {
  public let contentHash: Data
  public let epoch: UInt64
  /// The vault nodes the roster lists: only they sign checkpoints of it.
  public let vaultNodes: Set<String>
  /// When the next stored roster was issued; nil when this one is the newest.
  public let successorIssuedAt: Int64?
}

struct StoredRoster {
  let version: UInt64
  let contentHash: Data
  let previousHash: Data?
  let epoch: Int64
  let issuedAt: Int64
  let development: Int64
  let object: Data
  let acceptedAt: Int64

  /// Whether every column says what the roster's own bytes say.
  func agrees(with roster: VerifiedRoster) -> Bool {
    version == roster.rosterVersion && contentHash == roster.contentHash
      && previousHash == roster.document.previousHash && epoch == Int64(clamping: roster.document.epoch)
      && issuedAt == roster.issuedAt && development == (roster.acceptedUnderDevelopmentKey ? 1 : 0)
  }
}

struct StoredCheckpoint {
  let rosterVersion: Int64
  let issuedAt: Int64
  let object: Data
  let acceptedAt: Int64
}
