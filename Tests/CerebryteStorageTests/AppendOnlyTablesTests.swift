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

@Test(.timeLimit(.minutes(1))) func aSoundReplaceGuardPassesAndTheTryLeavesNoTrace() throws {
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

@Test(.timeLimit(.minutes(1))) func aTableWithoutAReplaceGuardHasEveryKeyOpen() throws {
  let check = try checkReplaceGuards(in: try scratchLog())
  #expect(check.openKeys == ["log (hash)", "log (sequence)"])
  #expect(
    check.replacedKeys == ["log (hash): not refused", "log (sequence): not refused"])
  #expect(check.unchecked.isEmpty)
}

/// A guard that names the key but does not fire passes the reading of the schema, and is caught by trying it.
@Test(.timeLimit(.minutes(1))) func aGuardThatDoesNotFireIsCaughtByTryingAReplace() throws {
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
@Test(.timeLimit(.minutes(1))) func aReplaceRefusedForAnotherReasonIsReported() throws {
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

@Test(.timeLimit(.minutes(1))) func anAppendOnlyTableWithoutARowIsLeftForACheckByHand() throws {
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
@Test(.timeLimit(.minutes(1))) func partialAndExpressionUniqueIndexesAreLeftForACheckByHand() throws {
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

/// A table that allows some updates, as a job queue's does: an update refusal that only some rows meet, and no
/// delete refusal. Two rows: a done job, then a queued one.
private func scratchJobs() throws -> Connection {
  let connection = try Connection.openInMemory()
  try connection.execute(
    """
    CREATE TABLE jobs (id BLOB PRIMARY KEY, tag TEXT NOT NULL UNIQUE, state TEXT NOT NULL) STRICT;
    CREATE TRIGGER jobs_done_is_final BEFORE UPDATE ON jobs WHEN OLD.state = 'done'
    BEGIN SELECT RAISE(ABORT, 'a done job never changes'); END;
    INSERT INTO jobs (id, tag, state) VALUES (x'01', 'a', 'done'), (x'02', 'b', 'queued');
    """)
  return connection
}

/// The replace guards of `scratchJobs`: one refusing an insert on each key, one an update onto each.
private let jobsReplaceGuards: StaticString = """
  CREATE TRIGGER jobs_no_replace BEFORE INSERT ON jobs
  WHEN EXISTS (SELECT 1 FROM jobs WHERE id = NEW.id) OR EXISTS (SELECT 1 FROM jobs WHERE tag = NEW.tag)
    OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid)
  BEGIN SELECT RAISE(ABORT, 'a job is never replaced'); END;

  CREATE TRIGGER jobs_no_replacing_update BEFORE UPDATE ON jobs
  WHEN EXISTS (SELECT 1 FROM jobs WHERE id = NEW.id AND rowid IS NOT OLD.rowid)
    OR EXISTS (SELECT 1 FROM jobs WHERE tag = NEW.tag AND rowid IS NOT OLD.rowid)
    OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid)
  BEGIN SELECT RAISE(ABORT, 'a job is never replaced'); END;
  """

private func jobRows(in connection: Connection) throws -> [String] {
  try connection.rows("SELECT rowid || ' ' || hex(id) || ' ' || tag || ' ' || state FROM jobs ORDER BY rowid")
  {
    try $0.text(0)
  }
}

/// A table that only some of its update refusals guard is checked too, on insert and on update, and every key of it
/// is open until it refuses both.
@Test(.timeLimit(.minutes(1))) func aTableThatAllowsSomeUpdatesIsOpenOnInsertAndOnUpdate() throws {
  let connection = try scratchJobs()
  #expect(try appendOnlyTables(in: connection).isEmpty)
  #expect(try guardedTables(in: connection) == ["jobs"])
  let check = try checkReplaceGuards(in: connection)
  #expect(
    check.openKeys == [
      "jobs (id)", "jobs (tag)", "jobs (rowid)", "jobs (id) on update", "jobs (tag) on update",
      "jobs (rowid) on update",
    ])
  #expect(
    check.replacedKeys == [
      "jobs (id): not refused", "jobs (tag): not refused", "jobs (rowid): not refused",
      "jobs (id) on update: not refused", "jobs (tag) on update: not refused",
      "jobs (rowid) on update: not refused",
    ])
  #expect(check.unchecked.isEmpty)
  #expect(try keysOpenToReplace(in: connection) == check.openKeys)
  #expect(try jobRows(in: connection) == ["1 01 a done", "2 02 b queued"])
}

@Test(.timeLimit(.minutes(1))) func guardsOnInsertAndOnUpdatePassAndTheTriesLeaveNoTrace() throws {
  let connection = try scratchJobs()
  try connection.execute(jobsReplaceGuards)
  #expect(try checkReplaceGuards(in: connection) == .passed)
  #expect(try keysOpenToReplace(in: connection).isEmpty)
  #expect(try jobRows(in: connection) == ["1 01 a done", "2 02 b queued"])
  #expect(try connection.row("SELECT count(*) FROM temp.sqlite_schema") { try $0.integer(0) } == 0)
  try connection.execute("UPDATE jobs SET state = 'running' WHERE tag = 'b'")
  #expect(try jobRows(in: connection) == ["1 01 a done", "2 02 b running"])
}

/// An update onto another row's key that some other refusal stops, here the second row being done too, is not taken
/// for the key's guard, which never fires.
@Test(.timeLimit(.minutes(1))) func aReplacingUpdateRefusedForAnotherReasonIsReported() throws {
  let connection = try scratchJobs()
  try connection.execute(
    """
    CREATE TRIGGER jobs_no_replace BEFORE INSERT ON jobs
    WHEN EXISTS (SELECT 1 FROM jobs WHERE id = NEW.id) OR EXISTS (SELECT 1 FROM jobs WHERE tag = NEW.tag)
      OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid)
    BEGIN SELECT RAISE(ABORT, 'a done job never changes'); END;

    CREATE TRIGGER jobs_no_replacing_update BEFORE UPDATE ON jobs
    WHEN NEW.state = 'never' AND (EXISTS (SELECT 1 FROM jobs WHERE id = NEW.id AND rowid IS NOT OLD.rowid)
      OR EXISTS (SELECT 1 FROM jobs WHERE tag = NEW.tag AND rowid IS NOT OLD.rowid)
      OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid))
    BEGIN SELECT RAISE(ABORT, 'a job is never replaced'); END;

    UPDATE jobs SET state = 'done' WHERE tag = 'b';
    """)
  let check = try checkReplaceGuards(in: connection)
  #expect(check.openKeys.isEmpty)
  #expect(
    check.replacedKeys == [
      "jobs (id) on update: refused with \"a done job never changes\", not the key's update guard",
      "jobs (tag) on update: refused with \"a done job never changes\", not the key's update guard",
      "jobs (rowid) on update: refused with \"a done job never changes\", not the key's update guard",
    ])
}

/// Refusing any change to a key's columns guards it on update as well as refusing a conflict does.
@Test(.timeLimit(.minutes(1))) func refusingAKeysChangeGuardsItOnUpdate() throws {
  let connection = try scratchJobs()
  try connection.execute(
    """
    CREATE TRIGGER jobs_no_replace BEFORE INSERT ON jobs
    WHEN EXISTS (SELECT 1 FROM jobs WHERE id = NEW.id) OR EXISTS (SELECT 1 FROM jobs WHERE tag = NEW.tag)
      OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid)
    BEGIN SELECT RAISE(ABORT, 'a key never changes'); END;

    CREATE TRIGGER jobs_keys_never_change BEFORE UPDATE ON jobs
    WHEN NEW.id IS NOT OLD.id OR NEW.tag IS NOT OLD.tag OR NEW.rowid IS NOT OLD.rowid
    BEGIN SELECT RAISE(ABORT, 'a key never changes'); END;
    """)
  #expect(try checkReplaceGuards(in: connection) == .passed)
}

@Test(.timeLimit(.minutes(1))) func aTableThatAllowsSomeUpdatesWithOneRowIsLeftForACheckByHand() throws {
  let connection = try scratchJobs()
  try connection.execute(jobsReplaceGuards)
  try connection.execute("DELETE FROM jobs WHERE tag = 'b'")
  let check = try checkReplaceGuards(in: connection)
  #expect(check.unchecked == ["jobs: holds fewer than two rows to try an update that replaces on"])
  #expect(check.openKeys.isEmpty)
  #expect(check.replacedKeys.isEmpty)
}

/// An update trigger with no `WHEN` whose body refuses only some updates does not refuse them all.
@Test(.timeLimit(.minutes(1))) func anUpdateTriggerWithAConditionalBodyDoesNotRefuseEveryUpdate() throws {
  let connection = try scratchJobs()
  try connection.execute(
    """
    DROP TRIGGER jobs_done_is_final;
    CREATE TRIGGER jobs_done_is_final BEFORE UPDATE ON jobs
    BEGIN SELECT RAISE(ABORT, 'a done job never changes') WHERE OLD.state = 'done'; END;
    """)
  #expect(try keysOpenToReplace(in: connection).contains("jobs (id) on update"))
}
