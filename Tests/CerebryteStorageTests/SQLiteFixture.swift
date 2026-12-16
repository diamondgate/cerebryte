import CSQLite

/// Writes files with plain SQLite, outside the wrapper, to stand in for other applications' databases.
enum SQLiteFixture {
  struct Failure: Error {}

  static func createTable(at path: String) throws {
    var handle: OpaquePointer?
    guard sqlite3_open(path, &handle) == SQLITE_OK else { throw Failure() }
    defer { sqlite3_close(handle) }
    guard sqlite3_exec(handle, "CREATE TABLE other (x)", nil, nil, nil) == SQLITE_OK else { throw Failure() }
  }
}
