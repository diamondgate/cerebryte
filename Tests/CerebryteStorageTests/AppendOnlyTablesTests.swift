import CerebryteTestSupport
import Testing

@testable import CerebryteStorage

// The replace-guard check (CerebryteTestSupport) on scratch tables: what it finds by reading the schema and by trying
// a replace, and what it leaves for a check by hand.

/// An append-only log of the release-before shape, with one row: no replace guard yet.
private func scratchLog() throws -> Connection {
  let connection = try Connection.openInMemory()
  try connection.execute(
    """
    CREATE TABLE log (sequence INTEGER PRIMARY KEY, hash BLOB NOT NULL UNIQUE, at INTEGER NOT NULL) STRICT;
    CREATE TRIGGER log_no_update BEFORE UPDATE ON log BEGIN SELECT RAISE(ABORT, 'log is append-only'); END;
    CREATE TRIGGER log_no_delete BEFORE DELETE ON log BEGIN SELECT RAISE(ABORT, 'log is append-only'); END;
    INSERT INTO log (hash, at) VALUES (x'01', 1);
    """)
  return connection
}

private func logRows(in connection: Connection) throws -> [String] {
  try connection.rows("SELECT sequence || ' ' || hex(hash) || ' ' || at FROM log") { try $0.text(0) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSoundReplaceGuardPassesAndTheTryLeavesNoTrace() throws {
  let connection = try scratchLog()
  try connection.execute(
    """
    CREATE TRIGGER log_no_replace BEFORE INSERT ON log
    WHEN EXISTS (SELECT 1 FROM log WHERE sequence = NEW.sequence) OR EXISTS (SELECT 1 FROM log WHERE hash = NEW.hash)
    BEGIN SELECT RAISE(ABORT, 'log is append-only'); END;
    """)
  #expect(try appendOnlyTables(in: connection) == ["log"])
  #expect(try checkReplaceGuards(in: connection) == .passed)
  #expect(try logRows(in: connection) == ["1 01 1"])
  #expect(try connection.row("SELECT count(*) FROM temp.sqlite_schema") { try $0.integer(0) } == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTableWithoutAReplaceGuardHasEveryKeyOpen() throws {
  let check = try checkReplaceGuards(in: try scratchLog())
  #expect(check.openKeys == ["log (hash)", "log (sequence)"])
  #expect(
    check.replacedKeys == ["log (hash): not refused", "log (sequence): not refused"])
  #expect(check.unchecked.isEmpty)
}

/// A guard that names the key but does not fire passes the reading of the schema, and is caught by trying it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aGuardThatDoesNotFireIsCaughtByTryingAReplace() throws {
  let connection = try scratchLog()
  try connection.execute(
    """
    CREATE TRIGGER log_no_replace BEFORE INSERT ON log
    WHEN NEW.at < 0 AND (EXISTS (SELECT 1 FROM log WHERE sequence = NEW.sequence)
      OR EXISTS (SELECT 1 FROM log WHERE hash = NEW.hash))
    BEGIN SELECT RAISE(ABORT, 'log is append-only'); END;
    """)
  let check = try checkReplaceGuards(in: connection)
  #expect(check.openKeys.isEmpty)
  #expect(check.replacedKeys == ["log (hash): not refused", "log (sequence): not refused"])
  #expect(try logRows(in: connection) == ["1 01 1"])
}

/// A replace refused only by some other rule, here a refusal of its own, is not taken for the table's guard.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aReplaceRefusedForAnotherReasonIsReported() throws {
  let connection = try scratchLog()
  try connection.execute(
    """
    CREATE TRIGGER log_no_replace BEFORE INSERT ON log
    WHEN EXISTS (SELECT 1 FROM log WHERE sequence = NEW.sequence) OR EXISTS (SELECT 1 FROM log WHERE hash = NEW.hash)
    BEGIN SELECT RAISE(ABORT, 'something else'); END;
    """)
  #expect(
    try checkReplaceGuards(in: connection).replacedKeys == [
      "log (hash): refused with \"something else\", not the table's own refusal",
      "log (sequence): refused with \"something else\", not the table's own refusal",
    ])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAppendOnlyTableWithoutARowIsLeftForACheckByHand() throws {
  let connection = try scratchLog()
  try connection.execute(
    """
    CREATE TABLE empty (sequence INTEGER PRIMARY KEY) STRICT;
    CREATE TRIGGER empty_no_update BEFORE UPDATE ON empty BEGIN SELECT RAISE(ABORT, 'empty is append-only'); END;
    CREATE TRIGGER empty_no_delete BEFORE DELETE ON empty BEGIN SELECT RAISE(ABORT, 'empty is append-only'); END;
    CREATE TRIGGER empty_no_replace BEFORE INSERT ON empty
    WHEN EXISTS (SELECT 1 FROM empty WHERE sequence = NEW.sequence)
    BEGIN SELECT RAISE(ABORT, 'empty is append-only'); END;
    """)
  let check = try checkReplaceGuards(in: connection)
  #expect(check.unchecked == ["empty: holds no row to try a replace on"])
}

/// A partial or expression unique index is not a key the check can read or try, so it is named rather than thrown on.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func partialAndExpressionUniqueIndexesAreLeftForACheckByHand() throws {
  let connection = try scratchLog()
  try connection.execute(
    """
    CREATE TRIGGER log_no_replace BEFORE INSERT ON log
    WHEN EXISTS (SELECT 1 FROM log WHERE sequence = NEW.sequence) OR EXISTS (SELECT 1 FROM log WHERE hash = NEW.hash)
    BEGIN SELECT RAISE(ABORT, 'log is append-only'); END;
    CREATE UNIQUE INDEX log_by_hash_length ON log (length(hash), at);
    CREATE UNIQUE INDEX log_by_positive_time ON log (at) WHERE at > 0;
    """)
  let check = try checkReplaceGuards(in: connection)
  #expect(check.openKeys.isEmpty)
  #expect(check.replacedKeys.isEmpty)
  #expect(
    check.unchecked == [
      "log: unique index log_by_hash_length is on an expression; check by hand that a replace on it is refused",
      "log: unique index log_by_positive_time is partial; check by hand that a replace on it is refused",
    ])
}
