import CSQLite

/// A failed SQLite call. ``message`` is SQLite's own text, which may quote statement text but never bound
/// values, since every value is bound.
public struct SQLiteError: Error, Equatable, Sendable, CustomStringConvertible {
  public enum Kind: String, Sendable {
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
    /// SQLite had already rolled a transaction back by itself, after an error its body went on past: a statement the
    /// body ran afterwards, or the commit, was refused, and nothing of the transaction is stored. Not retryable: the
    /// body swallowed an error it should have thrown.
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

  /// A transaction body returned after SQLite had rolled the transaction back.
  static let transactionRolledBack = SQLiteError(
    kind: .rolledBack, code: cerebryte_sqlite_abort_rollback,
    message: "SQLite had already rolled the transaction back; its body returned instead of throwing the error"
  )

  private static let refusedStatementMessage =
    "SQLite had already rolled the transaction back; refusing a statement its body ran afterwards"

  static func misuse(_ message: String) -> SQLiteError {
    SQLiteError(kind: .misuse, code: SQLITE_MISUSE, message: message)
  }

  private static func kind(of code: Int32) -> Kind {
    // Only a commit hook produces this code, and only the connection installs one: to refuse a statement its
    // transaction body ran after SQLite had rolled the transaction back.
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
