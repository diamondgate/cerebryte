import Testing

@testable import CerebryteStorage

// SQLite's docs leave `NEW.rowid` in a BEFORE INSERT trigger undefined when the insert gives no rowid. The replace
// guards of queue migration 11 and worker migration 3 refuse a replace on the rowid with it, so what it holds is
// pinned here, for the SQLite this build runs on.

@Test(.timeLimit(.minutes(1))) func anInsertWithoutARowidShowsMinusOneToItsBeforeInsertTrigger() throws {
  let connection = try Connection.openInMemory()
  try connection.execute(
    """
    CREATE TABLE probe (value INTEGER NOT NULL) STRICT;
    CREATE TABLE seen (source TEXT NOT NULL, rowid_seen INTEGER);
    CREATE TRIGGER probe_sees BEFORE INSERT ON probe
    BEGIN INSERT INTO seen (source, rowid_seen) VALUES ('probe', NEW.rowid); END;
    CREATE TABLE source (value INTEGER NOT NULL) STRICT;
    INSERT INTO source (value) VALUES (3), (4);
    """)

  try connection.execute("INSERT INTO probe (value) VALUES (1)")
  try connection.execute("INSERT INTO probe (value) VALUES (2), (3), (4)")
  try connection.execute("INSERT INTO probe (value) SELECT value FROM source")

  let seen = try connection.rows("SELECT rowid_seen FROM seen ORDER BY rowid") { try $0.integer(0) }
  #expect(seen.count == 6)
  #expect(
    seen.allSatisfy { $0 == -1 },
    "the replace guards' rowid clause in queue migration 11 and worker migration 3 depends on NEW.rowid being -1"
  )
}
