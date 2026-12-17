import CerebryteProtocol
import Foundation

/// A ``ReplayStore`` that survives restarts. Keys are (signer, unique id), never signature bytes
/// (docs/protocol.md, "Design note: signature malleability").
///
/// Times are stored as whole Unix seconds. An entry is held while `now <= retainUntil`; storing the retention
/// rounded up and comparing it with `now` rounded up keeps that rule exact (for a whole number R and any t,
/// t <= R exactly when ceil(t) <= R), and rounding retention up errs towards holding longer.
public final class SQLiteReplayStore: ReplayStore {
  public static let migrations = [
    Migration(
      component: "replay", version: 1,
      sql: """
        CREATE TABLE replay_entries (
          signer       BLOB    NOT NULL,
          unique_id    BLOB    NOT NULL CHECK (length(unique_id) = 16),
          retain_until INTEGER NOT NULL,
          PRIMARY KEY (signer, unique_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX replay_entries_by_retain_until ON replay_entries (retain_until);
        """)
  ]

  /// Expired entries removed per insert, so pruning never makes one insert slow.
  static let pruneBatch: Int64 = 256

  private let database: Database

  public init(database: Database) { self.database = database }

  public func contains(_ key: ReplayKey, at now: Date) throws -> Bool {
    try database.withConnection { connection in
      try connection.row(
        "SELECT 1 FROM replay_entries WHERE signer = ?1 AND unique_id = ?2 AND retain_until >= ?3",
        [.blob(key.signer.wireEncoding), .blob(key.uniqueID.data), .integer(ceilingSeconds(now))]
      ) { _ in true } ?? false
    }
  }

  public func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool {
    try database.withConnection { connection in
      try connection.transaction { try Self.insert(key, retainUntil: retainUntil, at: now, in: connection) }
    }
  }

  /// ``insert(_:retainUntil:at:)`` inside the caller's transaction on `connection`, so the record commits or
  /// rolls back with the change it guards.
  public static func insert(
    _ key: ReplayKey, retainUntil: Date, at now: Date, in connection: Connection
  ) throws -> Bool {
    try connection.run(
      """
      DELETE FROM replay_entries WHERE (signer, unique_id) IN (
        SELECT signer, unique_id FROM replay_entries WHERE retain_until < ?1 LIMIT ?2)
      """, .integer(ceilingSeconds(now)), .integer(Self.pruneBatch))
    // One statement: inserts, or replaces only an entry no longer held.
    try connection.run(
      """
      INSERT INTO replay_entries (signer, unique_id, retain_until) VALUES (?1, ?2, ?3)
      ON CONFLICT (signer, unique_id) DO UPDATE SET retain_until = excluded.retain_until
      WHERE replay_entries.retain_until < ?4
      """, .blob(key.signer.wireEncoding), .blob(key.uniqueID.data),
      .integer(ceilingSeconds(retainUntil)),
      .integer(ceilingSeconds(now)))
    return connection.changes == 1
  }

  /// Every entry still held at `now`.
  public static func holds(in connection: Connection, at now: Int64) throws -> [ReplayHold] {
    try connection.rows(
      "SELECT signer, unique_id, retain_until FROM replay_entries WHERE retain_until >= ?1", [.integer(now)]
    ) { row in
      ReplayHold(signer: try row.blob(0), uniqueID: try row.blob(1), retainUntil: try row.integer(2))
    }
  }

  /// Holds each entry, keeping the later expiry where one is already held. Inside the caller's transaction.
  static func hold(_ holds: [ReplayHold], in connection: Connection) throws {
    for hold in holds {
      try connection.run(
        """
        INSERT INTO replay_entries (signer, unique_id, retain_until) VALUES (?1, ?2, ?3)
        ON CONFLICT (signer, unique_id) DO UPDATE
        SET retain_until = max(replay_entries.retain_until, excluded.retain_until)
        """, .blob(hold.signer), .blob(hold.uniqueID), .integer(hold.retainUntil))
    }
  }
}

/// A replay record to keep across a restore: the replay key's encoded signer and unique id, held until
/// `retainUntil` (Unix seconds, inclusive).
public struct ReplayHold: Equatable, Sendable {
  public let signer: Data
  public let uniqueID: Data
  public let retainUntil: Int64

  public init(signer: Data, uniqueID: Data, retainUntil: Int64) {
    self.signer = signer
    self.uniqueID = uniqueID
    self.retainUntil = retainUntil
  }

  /// The encoded signer and unique id a hold keeps spent.
  struct Key: Hashable {
    let signer: Data
    let uniqueID: Data

    init(_ header: SignedObjectHeader) {
      signer = header.signer.wireEncoding
      uniqueID = header.uniqueID.data
    }
  }

  var key: Key { Key(signer: signer, uniqueID: uniqueID) }
}

extension ReplayHold.Key {
  init(signer: Data, uniqueID: Data) {
    self.signer = signer
    self.uniqueID = uniqueID
  }
}

/// Unix seconds rounded up. NaN reads as the earliest time; values outside Int64 saturate.
func ceilingSeconds(_ date: Date) -> Int64 {
  let seconds = date.timeIntervalSince1970.rounded(.up)
  guard !seconds.isNaN else { return .min }
  guard seconds < 0x1p63 else { return .max }
  guard seconds >= -0x1p63 else { return .min }
  return Int64(seconds)
}

extension UUID {
  /// The 16 bytes in RFC 9562 order.
  var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}
