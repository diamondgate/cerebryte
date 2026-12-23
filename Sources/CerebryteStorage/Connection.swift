import CSQLite
import Foundation

/// A value bound to, or read from, a statement. There is no floating-point case: stored state is integers,
/// text and bytes only.
public enum SQLiteValue: Sendable, Equatable {
  case null
  case integer(Int64)
  case text(String)
  case blob(Data)
}

/// One SQLite connection. Not thread-safe: share it through ``Database``.
///
/// The engine's SQL is accepted only as `StaticString`, so statement text is always a compile-time constant and
/// values can only arrive by binding. The one entry point for SQL built at run time is `Testing` SPI, for test
/// support alone.
public final class Connection {
  /// SQLite 3.37, the first release with STRICT tables.
  public static let minimumVersionNumber: Int32 = 3_037_000

  let handle: OpaquePointer
  private var statements: [String: Statement] = [:]
  private var inTransaction = false
  private let commitRefusal = CommitRefusal()

  /// Installs the commit and rollback hooks with an unretained pointer to ``commitRefusal``, which lives as long as the
  /// connection; `deinit` removes both before anything is released.
  private init(handle: OpaquePointer) {
    self.handle = handle
    let context = Unmanaged.passUnretained(commitRefusal).toOpaque()
    sqlite3_commit_hook(
      handle,
      { context in
        guard let context else { return 0 }
        return Unmanaged<CommitRefusal>.fromOpaque(context).takeUnretainedValue().isArmed ? 1 : 0
      },
      context)
    sqlite3_rollback_hook(
      handle,
      { context in
        guard let context else { return }
        Unmanaged<CommitRefusal>.fromOpaque(context).takeUnretainedValue().noteRollback()
      },
      context)
  }

  deinit {
    sqlite3_commit_hook(handle, nil, nil)
    sqlite3_rollback_hook(handle, nil, nil)
    statements.removeAll()
    sqlite3_close_v2(handle)
  }

  /// A private, in-memory database, for tests and scratch work.
  public static func openInMemory() throws -> Connection {
    try open(path: ":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
  }

  /// Refuses SQLite libraries older than ``minimumVersionNumber``.
  public static func checkLibraryVersion(_ number: Int32 = sqlite3_libversion_number()) throws(SQLiteError) {
    guard number >= minimumVersionNumber else {
      throw SQLiteError(
        kind: .unsupportedVersion, code: SQLITE_ERROR,
        message: "SQLite \(number) is older than \(minimumVersionNumber) (3.37)")
    }
  }

  /// Opens with extended result codes and the hardening every connection gets: defensive mode, no
  /// double-quoted string literals, no extension loading, untrusted schema, and foreign keys on.
  static func open(path: String, flags: Int32) throws -> Connection {
    try checkLibraryVersion()
    var handle: OpaquePointer?
    let result = sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_EXRESCODE, nil)
    guard result == SQLITE_OK, let handle else {
      let error = SQLiteError(code: result, database: handle)
      sqlite3_close_v2(handle)
      throw error
    }
    let connection = Connection(handle: handle)
    try connection.harden()
    return connection
  }

  private func harden() throws {
    let settings: [(Int32, Int32)] = [
      (SQLITE_DBCONFIG_DEFENSIVE, 1),
      (SQLITE_DBCONFIG_DQS_DML, 0),
      (SQLITE_DBCONFIG_DQS_DDL, 0),
      (SQLITE_DBCONFIG_TRUSTED_SCHEMA, 0),
    ]
    for (option, value) in settings {
      try check(cerebryte_sqlite3_db_config_int(handle, option, value))
    }
    // Libraries built without extension loading (the macOS system library) do not know the option.
    if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") == 0 {
      try check(cerebryte_sqlite3_db_config_int(handle, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, 0))
    }
    try execute("PRAGMA foreign_keys = ON")
    guard try scalarInteger("PRAGMA foreign_keys") == 1 else {
      throw SQLiteError.misuse("foreign keys could not be enabled")
    }
  }

  /// Runs one or more statements with no bound values: pragmas and schema.
  public func execute(_ sql: StaticString) throws(SQLiteError) {
    try execute(text: sql.description)
  }

  /// `PRAGMA name = value` for integer pragmas, which do not accept bound parameters. The value is formatted
  /// from an integer, so nothing but digits reaches the statement.
  func setPragma(_ name: StaticString, to value: Int64) throws(SQLiteError) {
    try execute(text: "PRAGMA \(name) = \(value)")
  }

  /// Runs `sql`, built at run time, with no bound values. Test support alone imports this SPI, to try a statement
  /// on each table a schema lists; a test in CerebryteStorageTests fails if an engine source reaches it.
  @_spi(Testing) public func execute(built sql: String) throws(SQLiteError) {
    try execute(text: sql)
  }

  private func execute(text: String) throws(SQLiteError) {
    var errorMessage: UnsafeMutablePointer<CChar>?
    let result = sqlite3_exec(handle, text, nil, nil, &errorMessage)
    defer { sqlite3_free(errorMessage) }
    guard result == SQLITE_OK else {
      let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errstr(result))
      throw SQLiteError(kindOf: result, code: sqlite3_extended_errcode(handle), sqliteMessage: message)
    }
  }

  /// A prepared statement for `sql`, which must be exactly one statement. Statements are cached per
  /// connection and reset on reuse.
  public func prepare(_ sql: StaticString) throws(SQLiteError) -> Statement {
    let text = sql.description
    if let cached = statements[text] {
      cached.reset()
      return cached
    }
    let statement = try Statement(sql: text, database: handle)
    statements[text] = statement
    return statement
  }

  /// Runs one statement to completion.
  public func run(_ sql: StaticString, _ values: SQLiteValue...) throws(SQLiteError) {
    try run(sql, values)
  }

  public func run(_ sql: StaticString, _ values: [SQLiteValue]) throws(SQLiteError) {
    let statement = try prepare(sql)
    try statement.bind(values)
    while try statement.step() {}
  }

  /// Every row of one statement, each read by `read` while it is current.
  public func rows<T>(
    _ sql: StaticString, _ values: [SQLiteValue] = [], _ read: (Row) throws -> T
  ) throws -> [T] {
    let statement = try prepare(sql)
    try statement.bind(values)
    var result: [T] = []
    while try statement.step() {
      result.append(try read(statement.currentRow))
    }
    return result
  }

  /// The first row of one statement, if any.
  public func row<T>(
    _ sql: StaticString, _ values: [SQLiteValue] = [], _ read: (Row) throws -> T
  ) throws -> T? {
    let statement = try prepare(sql)
    try statement.bind(values)
    guard try statement.step() else { return nil }
    let value = try read(statement.currentRow)
    statement.reset()
    return value
  }

  func scalarInteger(_ sql: StaticString) throws -> Int64? { try row(sql) { try $0.integer(0) } }

  func scalarText(_ sql: StaticString) throws -> String? { try row(sql) { try $0.text(0) } }

  /// Rows changed by the most recent INSERT, UPDATE or DELETE.
  public var changes: Int { Int(sqlite3_changes64(handle)) }

  /// Runs `body` in a `BEGIN IMMEDIATE` transaction: committed if it returns, rolled back if it or the
  /// commit throws. Transactions do not nest.
  ///
  /// After some errors SQLite rolls the whole transaction back by itself (https://sqlite.org/lang_transaction.html).
  /// A body that went on past one would run its later statements outside any transaction, each stored on its own, so
  /// while it runs the connection refuses every commit but its own `COMMIT`: such a statement fails as `rolledBack`.
  /// If the body returns anyway, the transaction fails as `rolledBack` too, even when the body has opened another
  /// one, which is rolled back. Nothing of it is stored.
  public func transaction<T>(_ body: () throws -> T) throws -> T {
    guard !inTransaction else { throw SQLiteError.misuse("transactions do not nest") }
    try execute("BEGIN IMMEDIATE")
    inTransaction = true
    commitRefusal.arm()
    defer {
      inTransaction = false
      commitRefusal.isArmed = false
    }
    do {
      let result = try body()
      // Being in a transaction is not enough: the body may have opened one of its own after SQLite's rollback.
      guard !commitRefusal.sawRollback && sqlite3_get_autocommit(handle) == 0 else {
        throw SQLiteError.transactionRolledBack
      }
      commitRefusal.isArmed = false
      try execute("COMMIT")
      return result
    } catch {
      if sqlite3_get_autocommit(handle) == 0 {
        try? execute("ROLLBACK")
      }
      throw error
    }
  }

  func check(_ result: Int32) throws(SQLiteError) {
    guard result == SQLITE_OK else { throw SQLiteError(code: result, database: handle) }
  }
}

/// Whether the connection's commit hook refuses commits, which it does only while a transaction body runs, and whether
/// SQLite has rolled the transaction back since then. Read and set by the hooks, on the thread that runs the statement
/// committing or rolling back.
private final class CommitRefusal {
  var isArmed = false
  private(set) var sawRollback = false

  func arm() {
    isArmed = true
    sawRollback = false
  }

  /// SQLite calls the rollback hook for a rollback of the whole transaction alone, never for a statement's own or a
  /// rollback to a savepoint.
  func noteRollback() {
    if isArmed { sawRollback = true }
  }
}

/// A prepared statement, finalized when released.
public final class Statement {
  private let handle: OpaquePointer
  private let database: OpaquePointer

  init(sql: String, database: OpaquePointer) throws(SQLiteError) {
    var handle: OpaquePointer?
    // The tail points into the C string, so it is read before the string is released.
    let (result, rest) = sql.withCString { text in
      var tail: UnsafePointer<CChar>?
      let result = sqlite3_prepare_v3(database, text, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &handle, &tail)
      return (result, tail.map { String(cString: $0) } ?? "")
    }
    guard result == SQLITE_OK, let handle else {
      sqlite3_finalize(handle)
      throw SQLiteError(code: result, database: database)
    }
    guard rest.allSatisfy(\.isWhitespace) else {
      sqlite3_finalize(handle)
      throw .misuse("prepare takes exactly one statement")
    }
    self.handle = handle
    self.database = database
  }

  deinit { sqlite3_finalize(handle) }

  func reset() {
    sqlite3_reset(handle)
    sqlite3_clear_bindings(handle)
  }

  /// Binds every parameter, in order; the count must match the statement's.
  public func bind(_ values: [SQLiteValue]) throws(SQLiteError) {
    reset()
    guard Int(sqlite3_bind_parameter_count(handle)) == values.count else {
      throw .misuse("statement takes \(sqlite3_bind_parameter_count(handle)) values, got \(values.count)")
    }
    for (offset, value) in values.enumerated() {
      let index = Int32(offset + 1)
      let result: Int32
      switch value {
      case .null:
        result = sqlite3_bind_null(handle, index)
      case .integer(let integer):
        result = sqlite3_bind_int64(handle, index, integer)
      case .text(let text):
        result = text.withCString {
          sqlite3_bind_text64(handle, index, $0, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8))
        }
      case .blob(let data) where data.isEmpty:
        // A null pointer would bind NULL, not an empty blob.
        result = sqlite3_bind_zeroblob(handle, index, 0)
      case .blob(let data):
        result = data.withUnsafeBytes {
          sqlite3_bind_blob64(handle, index, $0.baseAddress, UInt64($0.count), transient)
        }
      }
      guard result == SQLITE_OK else { throw SQLiteError(code: result, database: database) }
    }
  }

  /// Advances; true when a row is current.
  public func step() throws(SQLiteError) -> Bool {
    switch sqlite3_step(handle) {
    case SQLITE_ROW: return true
    case SQLITE_DONE: return false
    case let result: throw SQLiteError(code: result, database: database)
    }
  }

  /// The current row; valid until the next step or reset.
  public var currentRow: Row { Row(statement: handle) }
}

/// SQLITE_TRANSIENT: SQLite copies bound text and blobs before the bind call returns.
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The current row of a statement. Reads check the column's storage class, so a schema mismatch is an error
/// rather than a silent zero or empty value.
public struct Row {
  fileprivate let statement: OpaquePointer

  public func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }

  public func integer(_ column: Int32) throws(SQLiteError) -> Int64 {
    try expect(SQLITE_INTEGER, at: column)
    return sqlite3_column_int64(statement, column)
  }

  public func optionalInteger(_ column: Int32) throws(SQLiteError) -> Int64? {
    isNull(column) ? nil : try integer(column)
  }

  public func text(_ column: Int32) throws(SQLiteError) -> String {
    try expect(SQLITE_TEXT, at: column)
    guard let bytes = sqlite3_column_text(statement, column) else { return "" }
    let count = Int(sqlite3_column_bytes(statement, column))
    return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
  }

  public func optionalText(_ column: Int32) throws(SQLiteError) -> String? {
    isNull(column) ? nil : try text(column)
  }

  public func blob(_ column: Int32) throws(SQLiteError) -> Data {
    try expect(SQLITE_BLOB, at: column)
    guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
  }

  public func optionalBlob(_ column: Int32) throws(SQLiteError) -> Data? {
    isNull(column) ? nil : try blob(column)
  }

  private func expect(_ type: Int32, at column: Int32) throws(SQLiteError) {
    let actual = sqlite3_column_type(statement, column)
    guard actual == type else {
      throw SQLiteError(
        kind: .typeMismatch, code: SQLITE_MISMATCH,
        message: "column \(column) has type \(actual), not \(type)")
    }
  }
}
