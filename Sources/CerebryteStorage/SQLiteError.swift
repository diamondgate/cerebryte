import CSQLite

/// A failed SQLite call. ``message`` is SQLite's own text, which may quote statement text but never bound
/// values, since every value is bound.
public struct SQLiteError: Error, Equatable, Sendable, CustomStringConvertible {
  public enum Kind: String, CaseIterable, Sendable {
    case busy
    case constraint
    case corrupt
    case full
    case readOnly = "read_only"
    case notADatabase = "not_a_database"
    case cannotOpen = "cannot_open"
    /// A column held a different storage class than the caller read.
    case typeMismatch = "type_mismatch"
    /// The SQLite library is older than ``Connection/minimumVersionNumber``.
    case unsupportedVersion = "unsupported_version"
    /// A transaction body went on past the end of its transaction: SQLite had rolled it back by itself after an error
    /// the body swallowed, or the body tried to commit it itself. A statement the body ran afterwards, or the
    /// transaction once the body returned, was refused, and nothing of the transaction is stored. Not retryable: the
    /// body has a defect.
    case rolledBack = "rolled_back"
    case misuse
    case other
  }

  public let kind: Kind
  /// SQLite's extended result code.
  public let code: Int32
  public let message: String

  public init(kind: Kind, code: Int32, message: String) {
    self.kind = kind
    self.code = code
    self.message = message
  }

  init(code: Int32, database: OpaquePointer?) {
    let message =
      database.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code))
    self.init(kindOf: code, code: code, sqliteMessage: message)
  }

  /// SQLite's own message, but for the commit hook's refusal, which SQLite reports as a failed constraint.
  init(kindOf result: Int32, code: Int32, sqliteMessage message: String) {
    let kind = Self.kind(of: result)
    self.init(kind: kind, code: code, message: kind == .rolledBack ? Self.refusedStatementMessage : message)
  }

  /// A transaction body returned after its transaction was rolled back, even if it has opened another since.
  static let transactionRolledBack = SQLiteError(
    kind: .rolledBack, code: cerebryte_sqlite_abort_rollback,
    message: "the transaction was rolled back while its body ran; the body returned instead of failing"
  )

  private static let refusedStatementMessage =
    "a commit was refused while a transaction body was running: SQLite had rolled the transaction back, or the body"
    + " tried to commit it itself"

  static func misuse(_ message: String) -> SQLiteError {
    SQLiteError(kind: .misuse, code: SQLITE_MISUSE, message: message)
  }

  private static func kind(of code: Int32) -> Kind {
    // Only a commit hook produces this code, and only the connection installs one: to refuse every commit but its own
    // while a transaction body runs.
    if code == cerebryte_sqlite_constraint_commithook { return .rolledBack }
    return switch code & 0xFF {
    case SQLITE_BUSY, SQLITE_LOCKED: .busy
    case SQLITE_CONSTRAINT: .constraint
    case SQLITE_CORRUPT: .corrupt
    case SQLITE_FULL: .full
    case SQLITE_READONLY: .readOnly
    case SQLITE_NOTADB: .notADatabase
    case SQLITE_CANTOPEN: .cannotOpen
    case SQLITE_MISUSE: .misuse
    default: .other
    }
  }

  public var description: String { "SQLite \(kind.rawValue) (\(code)): \(message)" }
}
