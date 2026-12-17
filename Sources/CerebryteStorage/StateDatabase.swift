import CSQLite

/// One kind of state database: its file name, the `application_id` stamped into its header, and its
/// migrations. A file stamped for another kind, or by another application, is never opened as this one.
public struct DatabaseKind: Sendable {
  /// File stem; the database is `<name>.sqlite` in the state directory.
  public let name: String
  public let applicationID: Int32
  public let migrations: [Migration]
  /// For a kind with a replay store: every object the database being replaced has seen as spent. A restore
  /// carries them into the restored database, so restoring never makes an accepted object acceptable again.
  public let replayHolds: (@Sendable (Connection, _ now: Int64) throws -> [ReplayHold])?
  /// For a kind with ``RosterStore``'s tables: a restore carries newer rosters and the newer checkpoint
  /// forward from the database it replaces, so restoring never moves a node's roster backwards.
  public let carriesRosters: Bool

  public init(
    name: String, applicationID: Int32, migrations: [Migration],
    replayHolds: (@Sendable (Connection, _ now: Int64) throws -> [ReplayHold])? = nil,
    carriesRosters: Bool = false
  ) {
    self.name = name
    self.applicationID = applicationID
    self.migrations = migrations
    self.replayHolds = replayHolds
    self.carriesRosters = carriesRosters
  }

  func path(in directory: String) -> String { "\(directory)/\(name).sqlite" }
}

/// Opens state databases in an owner-only state directory.
///
/// Every database runs in WAL mode with full synchronous commits (an acknowledged replay entry survives power
/// loss) and exclusive locking, so a second process on the same state directory fails instead of sharing it.
public enum StateDatabase {
  public static let defaultBusyTimeoutMilliseconds: Int32 = 5000

  /// Opens or creates `kind`'s database in `directory` and migrates it forward. A database with migration
  /// history is snapshotted before any pending migration runs.
  public static func open(
    _ kind: DatabaseKind, in directory: String, at now: Int64,
    busyTimeoutMilliseconds: Int32 = defaultBusyTimeoutMilliseconds
  ) throws(StorageError) -> Database {
    let (connection, registration) = try openConnection(
      kind, in: directory, busyTimeoutMilliseconds: busyTimeoutMilliseconds)
    let pending = try Migrator.pending(kind.migrations, in: connection)
    if !pending.isEmpty, try Migrator.hasHistory(connection) {
      try Snapshots.take(of: connection, kind: kind, in: directory, label: "pre-migration", at: now)
    }
    try Migrator.apply(pending, to: connection, at: now)
    return Database(connection, registration: registration)
  }

  /// Opens, configures and identity-checks the database without migrating it. The file stays registered as
  /// open in this process while the registration lives.
  static func openConnection(
    _ kind: DatabaseKind, in directory: String, busyTimeoutMilliseconds: Int32
  ) throws(StorageError) -> (Connection, OpenDatabases.Registration) {
    try OwnerOnlyPath.checkDirectory(directory)
    let path = kind.path(in: directory)
    return try OpenDatabases.opening(path) { () throws(StorageError) in
      try OwnerOnlyPath.prepareFile(path)
      let connection = try openFile(path, flags: SQLITE_OPEN_READWRITE)
      return try mapped {
        try connection.check(sqlite3_busy_timeout(connection.handle, busyTimeoutMilliseconds))
        try configure(connection)
        return connection
      }.checkingIdentity(of: kind, mayStamp: true)
    }
  }

  private static func configure(_ connection: Connection) throws {
    // Exclusive locking before WAL: the WAL index then lives in process memory, with no shared-memory file.
    guard try connection.scalarText("PRAGMA locking_mode = EXCLUSIVE") == "exclusive",
      try connection.scalarText("PRAGMA journal_mode = WAL") == "wal"
    else { throw SQLiteError.misuse("could not set exclusive WAL mode") }
    try connection.execute("PRAGMA synchronous = FULL")
    guard try connection.scalarInteger("PRAGMA synchronous") == 2 else {
      throw SQLiteError.misuse("could not set synchronous = FULL")
    }
    // Take the exclusive lock now, so a second process fails at open rather than at its first write.
    try connection.execute("BEGIN EXCLUSIVE; COMMIT")
  }

  /// Opens a database file, refusing symbolic links anywhere in its path.
  static func openFile(_ path: String, flags: Int32) throws(StorageError) -> Connection {
    do {
      return try mapped { try Connection.open(path: path, flags: flags | SQLITE_OPEN_NOFOLLOW) }
    } catch .sqlite(let error) where error.code == cerebryte_sqlite_cantopen_symlink {
      throw .symbolicLinkInPath(path: path)
    }
  }

  /// Runs SQLite work, reporting lock contention and non-database files as storage errors.
  static func mapped<T>(_ body: () throws -> T) throws(StorageError) -> T {
    do {
      return try body()
    } catch let error as StorageError {
      throw error
    } catch let error as SQLiteError where error.kind == .busy {
      throw .lockedByAnotherProcess
    } catch let error as SQLiteError where error.kind == .notADatabase {
      throw .foreignDatabase
    } catch let error as SQLiteError {
      throw .sqlite(error)
    } catch {
      throw .sqlite(.misuse("\(error)"))
    }
  }
}

extension Connection {
  /// Checks the `application_id` (stamping a brand-new, empty database when allowed) and the integrity check.
  func checkingIdentity(of kind: DatabaseKind, mayStamp: Bool) throws(StorageError) -> Connection {
    try StateDatabase.mapped {
      let applicationID = try scalarInteger("PRAGMA application_id") ?? 0
      if applicationID == 0, mayStamp, try scalarInteger("SELECT count(*) FROM sqlite_schema") == 0 {
        try setPragma("application_id", to: Int64(kind.applicationID))
      } else if applicationID != Int64(kind.applicationID) {
        throw SQLiteError(kind: .notADatabase, code: SQLITE_NOTADB, message: "not a \(kind.name) database")
      }
    }
    let check = try StateDatabase.mapped { try scalarText("PRAGMA quick_check") }
    guard check == "ok" else { throw .integrityCheckFailed(check ?? "no result") }
    return self
  }
}
