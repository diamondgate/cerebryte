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
    self.init(kind: Self.kind(of: code), code: code, message: message)
  }

  static func misuse(_ message: String) -> SQLiteError {
    SQLiteError(kind: .misuse, code: SQLITE_MISUSE, message: message)
  }

  private static func kind(of code: Int32) -> Kind {
    switch code & 0xFF {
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
