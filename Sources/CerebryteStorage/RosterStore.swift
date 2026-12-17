import CerebryteProtocol
import Foundation

/// The roster chain a node holds, from version 1, and the newest checkpoint, in a state database with the
/// `roster` component (docs/spec/roster.md, "Persistence and re-verification"). The coordinator and workers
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
        """)
  ]

  private let database: Database
  private let rosterVerifier: RosterVerifier
  private let checkpointVerifier: RosterCheckpointVerifier
  private let clock: any WallClock

  public init(database: Database, trust: FleetTrust, clock: any WallClock) {
    let replayStore = SQLiteReplayStore(database: database)
    self.database = database
    self.rosterVerifier = trust.rosterVerifier(clock: clock, replayStore: replayStore)
    self.checkpointVerifier = trust.checkpointVerifier(clock: clock, replayStore: replayStore)
    self.clock = clock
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
    var head: VerifiedRoster?
    for row in rows {
      let roster: VerifiedRoster
      do {
        roster = try rosterVerifier.reverify(row.object, current: head)
      } catch {
        throw RosterLoadError(version: row.version, reason: .refused(error))
      }
      guard row.agrees(with: roster) else {
        throw RosterLoadError(version: row.version, reason: .columnsDisagree)
      }
      head = roster
    }
    guard let head else { return RosterLoad(held: nil, chainLength: 0, checkpointRefusal: nil) }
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

  /// Records `checked` against replay and stores it, inside the caller's transaction on `connection`, so both
  /// commit or neither does. Throws ``RosterRejection`` or a storage error.
  public func adopt(_ checked: CheckedRoster, in connection: Connection, at now: Int64) throws
    -> VerifiedRoster
  {
    let roster = try rosterVerifier.commit(checked) { key, retainUntil, at in
      try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
    }
    try connection.run(
      """
      INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
      """, .integer(Int64(clamping: roster.rosterVersion)), .blob(roster.contentHash),
      roster.document.previousHash.map(SQLiteValue.blob) ?? .null,
      .integer(Int64(clamping: roster.document.epoch)),
      .integer(roster.issuedAt), .integer(roster.acceptedUnderDevelopmentKey ? 1 : 0), .blob(roster.encoded),
      .integer(now))
    return roster
  }

  /// Adopts `encoded` as the successor of what `held` holds, in its own transaction: for a node that keeps
  /// nothing else in the same transaction. A roster already stored is a repeat and changes nothing.
  public func adopt(_ encoded: Data, onto held: HeldRoster?) throws(RosterStoreError) -> RosterAdoption {
    if try isHeld(encoded) { return RosterAdoption(held: held, adopted: false) }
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

  /// Whether a roster with `encoded`'s content hash is stored: a copy, perhaps with re-encoded signatures, of
  /// one already adopted. False for bytes that are not a signed object.
  public func isHeld(_ encoded: Data) throws(RosterStoreError) -> Bool {
    guard let object = try? SignedObject(parsing: encoded) else { return false }
    do {
      return try database.withConnection { connection in
        try Self.storesRoster(contentHash: object.contentHash, in: connection)
      }
    } catch {
      throw .storeUnavailable
    }
  }

  public static func storesRoster(contentHash: Data, in connection: Connection) throws -> Bool {
    try connection.row("SELECT 1 FROM rosters WHERE content_hash = ?1", [.blob(contentHash)]) { _ in true }
      ?? false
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

  /// Records `checked` against replay and keeps it if it supersedes the stored checkpoint, inside the
  /// caller's transaction. Throws ``RosterCheckpointRejection`` or a storage error.
  public func adoptCheckpoint(
    _ checked: CheckedCheckpoint, in connection: Connection, at now: Int64
  ) throws -> CheckpointAdoption {
    let checkpoint = try checkpointVerifier.commit(checked) { key, retainUntil, at in
      try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
    }
    if let stored = try Self.storedCheckpoint(in: connection),
      !checkpoint.supersedes(
        heldRosterVersion: UInt64(clamping: stored.rosterVersion), heldIssuedAt: stored.issuedAt)
    {
      return CheckpointAdoption(checkpoint: checkpoint, kept: false)
    }
    try connection.run(
      """
      INSERT INTO roster_checkpoint (slot, roster_version, issued_at, object, accepted_at) VALUES (1, ?1, ?2, ?3, ?4)
      ON CONFLICT (slot) DO UPDATE SET roster_version = excluded.roster_version,
        issued_at = excluded.issued_at, object = excluded.object, accepted_at = excluded.accepted_at
      """, .integer(Int64(clamping: checkpoint.rosterVersion)), .integer(checkpoint.issuedAt),
      .blob(checkpoint.encoded), .integer(now))
    return CheckpointAdoption(checkpoint: checkpoint, kept: true)
  }

  /// Adopts a checkpoint of `held`'s head in its own transaction. A copy of the stored checkpoint is a repeat
  /// and changes nothing.
  public func adoptCheckpoint(_ encoded: Data, onto held: HeldRoster) throws(RosterStoreError) -> HeldRoster {
    let checked: CheckedCheckpoint
    do {
      checked = try checkCheckpoint(encoded, of: held.head)
    } catch .object(.replayed) {
      guard try isStoredCheckpoint(encoded) else { throw .checkpoint(.object(.replayed)) }
      return held
    } catch {
      throw .checkpoint(error)
    }
    let now = wholeSeconds(clock.now())
    let adoption = try write { connection in try adoptCheckpoint(checked, in: connection, at: now) }
    return adoption.kept ? HeldRoster(head: held.head, checkpoint: adoption.checkpoint) : held
  }

  /// Whether `encoded` has the content hash of the stored checkpoint.
  public func isStoredCheckpoint(_ encoded: Data) throws(RosterStoreError) -> Bool {
    guard let object = try? SignedObject(parsing: encoded) else { return false }
    do {
      return try database.withConnection { connection in
        try Self.storedCheckpoint(in: connection).map { try SignedObject(parsing: $0.object).contentHash }
          == object.contentHash
      }
    } catch {
      throw .storeUnavailable
    }
  }

  // MARK: Rows

  static func storedRosters(in connection: Connection) throws -> [StoredRoster] {
    try connection.rows(
      """
      SELECT version, content_hash, previous_hash, epoch, issued_at, development, object
      FROM rosters ORDER BY version
      """
    ) { row in
      StoredRoster(
        version: UInt64(clamping: try row.integer(0)), contentHash: try row.blob(1),
        previousHash: try row.optionalBlob(2), epoch: try row.integer(3), issuedAt: try row.integer(4),
        development: try row.integer(5), object: try row.blob(6))
    }
  }

  static func storedCheckpoint(in connection: Connection) throws -> StoredCheckpoint? {
    try connection.row("SELECT roster_version, issued_at, object FROM roster_checkpoint WHERE slot = 1") {
      row in
      StoredCheckpoint(
        rosterVersion: try row.integer(0), issuedAt: try row.integer(1), object: try row.blob(2))
    }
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

  public var description: String {
    let what: String =
      switch reason {
      case .refused(let rejection): rejection.reason
      case .columnsDisagree: "stored_columns_disagree"
      case .unreadable: "store_unreadable"
      }
    return version.map { "roster version \($0): \(what)" } ?? what
  }
}

struct StoredRoster {
  let version: UInt64
  let contentHash: Data
  let previousHash: Data?
  let epoch: Int64
  let issuedAt: Int64
  let development: Int64
  let object: Data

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
}
