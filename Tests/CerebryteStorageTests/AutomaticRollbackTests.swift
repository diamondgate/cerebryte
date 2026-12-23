import CSQLite
import Testing

@testable import CerebryteStorage

// SQLite rolls a whole transaction back by itself when some statements in it fail: an INSERT, UPDATE or DELETE
// interrupted, or one that finds the database full, among others (https://sqlite.org/lang_transaction.html,
// "Response To Errors Within A Transaction"). A body that swallowed that error would carry on in autocommit, each
// later statement stored on its own. These tests make SQLite roll back for real, and check that nothing the body runs
// afterwards is stored and the transaction fails.

private func scratch() throws -> Connection {
  let connection = try Connection.openInMemory()
  try connection.execute("CREATE TABLE t (v INTEGER NOT NULL) STRICT")
  return connection
}

/// Inserts 100 000 rows: slow enough that the progress handler stops it after it has written, which rolls the
/// transaction back. An interrupt before it writes rolls back the statement alone.
private let slowInsert: StaticString = """
  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) INSERT INTO t SELECT i FROM n
  """

private let slowSelect: StaticString = """
  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) SELECT count(*) FROM n
  """

/// Runs `body` with every statement on `connection` interrupted after 1000 virtual machine steps, as
/// `sqlite3_interrupt` would.
private func interrupting<T>(_ connection: Connection, _ body: () throws -> T) rethrows -> T {
  sqlite3_progress_handler(connection.handle, 1000, { _ in 1 }, nil)
  defer { sqlite3_progress_handler(connection.handle, 0, nil, nil) }
  return try body()
}

/// Swallows the interrupted slow insert, as a careless body would; true when SQLite rolled the transaction back.
private func swallowedInterruptedInsert(on connection: Connection) -> Bool {
  interrupting(connection) { _ = try? connection.run(slowInsert) }
  return sqlite3_get_autocommit(connection.handle) != 0
}

private func values(in connection: Connection) throws -> [Int64] {
  try connection.rows("SELECT v FROM t ORDER BY v") { try $0.integer(0) }
}

@Test(.timeLimit(.minutes(1))) func aWriteAfterAnInterruptedInsertIsRefusedAndNothingIsStored() throws {
  let connection = try scratch()
  var rolledBack = false
  let error = #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (-1)")
      rolledBack = swallowedInterruptedInsert(on: connection)
      try connection.run("INSERT INTO t (v) VALUES (-2)")
    }
  }
  #expect(rolledBack)
  #expect(error?.kind == .rolledBack)
  #expect(error?.code == cerebryte_sqlite_constraint_commithook)
  #expect(try values(in: connection) == [])
  try connection.run("INSERT INTO t (v) VALUES (7)")
  #expect(try values(in: connection) == [7], "a statement outside any body commits after the failure")
}

@Test(.timeLimit(.minutes(1))) func aBodyThatSwallowsTheRollbackIsRefusedAtCommit() throws {
  let connection = try scratch()
  var rolledBack = false
  let error = #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (-1)")
      rolledBack = swallowedInterruptedInsert(on: connection)
      _ = try? connection.run("INSERT INTO t (v) VALUES (-2)")
      _ = try? connection.rows("SELECT v FROM t") { try $0.integer(0) }
    }
  }
  #expect(rolledBack)
  #expect(error?.kind == .rolledBack)
  #expect(error?.code == cerebryte_sqlite_abort_rollback)
  #expect(try values(in: connection) == [])
  try connection.transaction { try connection.run("INSERT INTO t (v) VALUES (3)") }
  try connection.run("INSERT INTO t (v) VALUES (4)")
  #expect(try values(in: connection) == [3, 4])
}

@Test(.timeLimit(.minutes(1))) func aWriteAfterTheDatabaseFillsIsRefusedAndNothingIsStored() throws {
  let connection = try scratch()
  try connection.execute("CREATE TABLE big (b BLOB NOT NULL) STRICT; PRAGMA max_page_count = 16")
  var full: SQLiteError?
  var rolledBack = false
  let error = #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (-1)")
      do throws(SQLiteError) {
        try connection.run("INSERT INTO big (b) VALUES (zeroblob(1000000))")
      } catch {
        full = error
      }
      rolledBack = sqlite3_get_autocommit(connection.handle) != 0
      try connection.run("INSERT INTO t (v) VALUES (-2)")
    }
  }
  #expect(full?.kind == .full)
  #expect(rolledBack)
  #expect(error?.kind == .rolledBack)
  #expect(try values(in: connection) == [])
}

@Test(.timeLimit(.minutes(1))) func aBodyThatCommitsOnItsOwnIsRefusedAndNothingIsStored() throws {
  let connection = try scratch()
  var commit: SQLiteError?
  let error = #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (-1)")
      do throws(SQLiteError) {
        try connection.execute("COMMIT")
      } catch {
        commit = error
      }
      try connection.run("INSERT INTO t (v) VALUES (-2)")
    }
  }
  #expect(commit?.kind == .rolledBack)
  #expect(error?.kind == .rolledBack)
  #expect(try values(in: connection) == [])
}

/// Errors SQLite rolls back only their own statement for leave the transaction open: the body may carry on, and
/// everything it then writes commits together.
@Test(.timeLimit(.minutes(1))) func aStatementRolledBackAloneLeavesTheTransactionToCommit() throws {
  let connection = try scratch()
  try connection.transaction {
    try connection.run("INSERT INTO t (v) VALUES (1)")
    interrupting(connection) { _ = try? connection.rows(slowSelect) { try $0.integer(0) } }
    _ = try? connection.run("INSERT INTO t (v) VALUES (NULL)")
    try connection.run("INSERT INTO t (v) VALUES (2)")
  }
  #expect(try values(in: connection) == [1, 2])
}

@Test(.timeLimit(.minutes(1))) func anUnswallowedAutomaticRollbackFailsWithSQLitesOwnError() throws {
  let connection = try scratch()
  let error = #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (-1)")
      try interrupting(connection) { try connection.run(slowInsert) }
    }
  }
  #expect(error?.code == SQLITE_INTERRUPT)
  #expect(try values(in: connection) == [])
}

/// The refusal of commits inside a body never turns a constraint violation into anything but a constraint.
@Test(.timeLimit(.minutes(1))) func constraintViolationsInABodyStayConstraints() throws {
  let connection = try scratch()
  try connection.execute(
    """
    CREATE TABLE u (k INTEGER PRIMARY KEY);
    CREATE TRIGGER t_refuses BEFORE INSERT ON t WHEN NEW.v = 99 BEGIN SELECT RAISE(ABORT, 'refused'); END
    """)
  try connection.run("INSERT INTO u (k) VALUES (1)")
  var codes: Set<Int32> = []
  try connection.transaction {
    for sql: StaticString in [
      "INSERT INTO t (v) VALUES (NULL)", "INSERT INTO u (k) VALUES (1)", "INSERT INTO t (v) VALUES (99)",
    ] {
      let error = #expect(throws: SQLiteError.self) { try connection.run(sql) }
      #expect(error?.kind == .constraint)
      let code = error?.code ?? 0
      #expect(code & 0xFF == SQLITE_CONSTRAINT)
      #expect(code != cerebryte_sqlite_constraint_commithook)
      codes.insert(code)
    }
    try connection.run("INSERT INTO t (v) VALUES (1)")
  }
  #expect(codes.count == 3, "not-null, primary key and trigger constraints have their own codes")
  #expect(try values(in: connection) == [1])
}

/// A nested call is refused as before, and leaves the outer body's refusal of commits in place.
@Test(.timeLimit(.minutes(1))) func aRefusedNestedTransactionLeavesTheOuterOneGuarded() throws {
  let connection = try scratch()
  var nested: SQLiteError?
  var commit: SQLiteError?
  let error = #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (-1)")
      do {
        try connection.transaction { try connection.run("INSERT INTO t (v) VALUES (-2)") }
      } catch {
        nested = error as? SQLiteError
      }
      do throws(SQLiteError) {
        try connection.execute("COMMIT")
      } catch {
        commit = error
      }
    }
  }
  #expect(nested?.kind == .misuse)
  #expect(commit?.kind == .rolledBack)
  #expect(error?.kind == .rolledBack)
  #expect(try values(in: connection) == [])
  try connection.transaction {
    try connection.run("INSERT INTO t (v) VALUES (1)")
    _ = try? connection.transaction {}
    try connection.run("INSERT INTO t (v) VALUES (2)")
  }
  #expect(try values(in: connection) == [1, 2])
}

/// Each connection refuses commits only while its own body runs.
@Test(.timeLimit(.minutes(1))) func anotherConnectionCommitsWhileABodyRuns() throws {
  let connection = try scratch()
  let other = try scratch()
  try connection.transaction {
    try other.run("INSERT INTO t (v) VALUES (5)")
    try connection.run("INSERT INTO t (v) VALUES (1)")
  }
  #expect(try values(in: other) == [5])
  #expect(try values(in: connection) == [1])
}

/// SQLite lets a statement outlive its connection's close. The connection removes its commit hook when it is released,
/// so a commit such a statement makes never reads the hook state released with it; run under the address sanitizer,
/// this catches the hook left in place.
@Test(.timeLimit(.minutes(1))) func aStatementHeldPastItsConnectionCommitsWithoutTheReleasedHook() throws {
  var connection: Connection? = try scratch()
  let insert = try #require(connection).prepare("INSERT INTO t (v) VALUES (?1)")
  connection = nil
  try insert.bind([.integer(1)])
  let stepped = try insert.step()
  #expect(!stepped)
}

@Test(.timeLimit(.minutes(1))) func theRefusalNamesItsKindWhereverTheErrorIsLogged() {
  #expect(SQLiteError.Kind.rolledBack.rawValue == "rolled_back")
  let description = SQLiteError.transactionRolledBack.description
  #expect(description.hasPrefix("SQLite rolled_back (\(cerebryte_sqlite_abort_rollback)): "))
}
