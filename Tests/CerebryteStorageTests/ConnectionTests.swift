import CerebryteStorage
import Foundation
import Testing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func libraryMeetsTheVersionFloorAndOlderOnesAreRefused() throws {
  try Connection.checkLibraryVersion()
  let error = #expect(throws: SQLiteError.self) { try Connection.checkLibraryVersion(3_036_999) }
  #expect(error?.kind == .unsupportedVersion)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func foreignKeysAreOnAndDoubleQuotedStringsAreRefused() throws {
  let connection = try Connection.openInMemory()
  try connection.execute(
    """
    CREATE TABLE parent (id INTEGER PRIMARY KEY) STRICT;
    CREATE TABLE child (parent INTEGER NOT NULL REFERENCES parent (id)) STRICT;
    """)
  #expect(throws: SQLiteError.self) { try connection.run("INSERT INTO child (parent) VALUES (1)") }
  // With double-quoted string literals allowed, this would read as the string 'nope'.
  #expect(throws: SQLiteError.self) { try connection.row("SELECT \"nope\"") { try $0.text(0) } }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func valuesRoundTripExactlyThroughBinding() throws {
  let connection = try Connection.openInMemory()
  try connection.execute("CREATE TABLE t (i INTEGER, s TEXT, b BLOB, n INTEGER) STRICT")
  let hostile = "x'); DROP TABLE t; -- \"quoted\" \u{0} null and ünïcødé"
  let values: [(Int64, String, Data)] = [
    (.min, hostile, Data([0, 1, 2, 255])), (.max, "", Data()), (0, "plain", Data(repeating: 7, count: 4096)),
  ]
  for (integer, text, blob) in values {
    try connection.run(
      "INSERT INTO t (i, s, b, n) VALUES (?1, ?2, ?3, ?4)", .integer(integer), .text(text), .blob(blob), .null
    )
  }
  let read = try connection.rows("SELECT i, s, b, n FROM t ORDER BY rowid") { row in
    (try row.integer(0), try row.text(1), try row.blob(2), try row.optionalInteger(3))
  }
  #expect(read.map(\.0) == values.map(\.0))
  #expect(read.map(\.1) == values.map(\.1))
  #expect(read.map(\.2) == values.map(\.2))
  #expect(read.allSatisfy { $0.3 == nil })
  #expect(try connection.row("SELECT count(*) FROM t") { try $0.integer(0) } == 3)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func readingTheWrongStorageClassIsAnError() throws {
  let connection = try Connection.openInMemory()
  #expect(throws: SQLiteError.self) { try connection.row("SELECT 'text'") { try $0.integer(0) } }
  #expect(throws: SQLiteError.self) { try connection.row("SELECT NULL") { try $0.blob(0) } }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func bindingTheWrongNumberOfValuesIsRefused() throws {
  let connection = try Connection.openInMemory()
  let error = #expect(throws: SQLiteError.self) { try connection.run("SELECT ?1, ?2", .integer(1)) }
  #expect(error?.kind == .misuse)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func prepareTakesExactlyOneStatement() throws {
  let connection = try Connection.openInMemory()
  let error = #expect(throws: SQLiteError.self) { try connection.run("SELECT 1; SELECT 2") }
  #expect(error?.kind == .misuse)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func transactionsCommitRollBackOnErrorAndDoNotNest() throws {
  let connection = try Connection.openInMemory()
  try connection.execute("CREATE TABLE t (v INTEGER NOT NULL UNIQUE) STRICT")
  try connection.transaction { try connection.run("INSERT INTO t (v) VALUES (1)") }
  struct Abort: Error {}
  #expect(throws: Abort.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (2)")
      throw Abort()
    }
  }
  #expect(throws: SQLiteError.self) {
    try connection.transaction {
      try connection.run("INSERT INTO t (v) VALUES (3)")
      try connection.run("INSERT INTO t (v) VALUES (1)")  // constraint: rolls back 3 as well
    }
  }
  let nested = #expect(throws: SQLiteError.self) {
    try connection.transaction { try connection.transaction {} }
  }
  #expect(nested?.kind == .misuse)
  #expect(try connection.rows("SELECT v FROM t ORDER BY v") { try $0.integer(0) } == [1])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func constraintViolationsAreReportedAsConstraints() throws {
  let connection = try Connection.openInMemory()
  try connection.execute("CREATE TABLE t (v INTEGER NOT NULL CHECK (v > 0)) STRICT")
  let error = #expect(throws: SQLiteError.self) { try connection.run("INSERT INTO t (v) VALUES (0)") }
  #expect(error?.kind == .constraint)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func cachedStatementsAreResetBetweenUses() throws {
  let connection = try Connection.openInMemory()
  for value in 1...3 {
    #expect(
      try connection.row("SELECT ?1 + 1", [.integer(Int64(value))]) { try $0.integer(0) } == Int64(value) + 1)
  }
}
