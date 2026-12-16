import Crypto
import Foundation

/// One forward step of a component's schema. Versions start at 1 and have no gaps. A shipped migration is
/// never edited: its checksum is recorded and re-checked on every open.
public struct Migration: Sendable {
  public let component: String
  public let version: Int64
  public let sql: StaticString

  public init(component: String, version: Int64, sql: StaticString) {
    self.component = component
    self.version = version
    self.sql = sql
  }

  /// SHA-256 of the SQL text.
  var checksum: Data { Data(SHA256.hash(data: Data(sql.description.utf8))) }
}

/// Applies migrations forward. Each migration and its ledger row commit in one transaction, so a failure
/// part-way leaves no trace and a re-run starts clean. Rollback is by snapshot (``Snapshots``).
public enum Migrator {
  struct Applied: Equatable {
    let component: String
    let version: Int64
    let checksum: Data
  }

  /// The migrations `connection` still needs, in order, after checking every applied migration against
  /// this engine's list.
  public static func pending(_ migrations: [Migration], in connection: Connection) throws(StorageError)
    -> [Migration]
  {
    try validate(migrations)
    let applied = try appliedMigrations(in: connection)
    let known = Dictionary(
      migrations.map { ("\($0.component)/\($0.version)", $0) }, uniquingKeysWith: { first, _ in first })
    for entry in applied {
      guard let migration = known["\(entry.component)/\(entry.version)"] else {
        throw .schemaNewerThanEngine(component: entry.component, version: entry.version)
      }
      guard migration.checksum == entry.checksum else {
        throw .migrationChecksumMismatch(component: entry.component, version: entry.version)
      }
    }
    let done = Set(applied.map { "\($0.component)/\($0.version)" })
    return migrations.filter { !done.contains("\($0.component)/\($0.version)") }
  }

  /// Whether any migration has been applied: a database with history gets a snapshot before migrating.
  static func hasHistory(_ connection: Connection) throws(StorageError) -> Bool {
    try !appliedMigrations(in: connection).isEmpty
  }

  /// Applies `pending` in order, each in its own transaction with its ledger row.
  /// A migration already in the ledger is refused by its primary key, so applying one twice fails cleanly.
  public static func apply(_ pending: [Migration], to connection: Connection, at now: Int64)
    throws(StorageError)
  {
    try StateDatabase.mapped {
      try createLedger(in: connection)
      for migration in pending {
        try connection.transaction {
          try connection.execute(migration.sql)
          try connection.run(
            "INSERT INTO schema_migrations (component, version, checksum, applied_at) VALUES (?1, ?2, ?3, ?4)",
            .text(migration.component), .integer(migration.version), .blob(migration.checksum),
            .integer(now))
        }
      }
    }
  }

  private static func createLedger(in connection: Connection) throws {
    try connection.execute(
      """
      CREATE TABLE IF NOT EXISTS schema_migrations (
        component  TEXT    NOT NULL,
        version    INTEGER NOT NULL CHECK (version > 0),
        checksum   BLOB    NOT NULL CHECK (length(checksum) = 32),
        applied_at INTEGER NOT NULL,
        PRIMARY KEY (component, version)
      ) STRICT, WITHOUT ROWID
      """)
  }

  private static func appliedMigrations(in connection: Connection) throws(StorageError) -> [Applied] {
    try StateDatabase.mapped {
      try createLedger(in: connection)
      return try connection.rows("SELECT component, version, checksum FROM schema_migrations") { row in
        Applied(component: try row.text(0), version: try row.integer(1), checksum: try row.blob(2))
      }
    }
  }

  /// Per component: versions 1, 2, 3 … in order, no gaps or duplicates.
  private static func validate(_ migrations: [Migration]) throws(StorageError) {
    var next: [String: Int64] = [:]
    for migration in migrations {
      guard migration.version == next[migration.component, default: 1] else { throw .invalidMigrationList }
      next[migration.component] = migration.version + 1
    }
  }
}
