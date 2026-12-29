import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

/// Stalls of each of a reading's samples past the spread limit, so the reading runs out of tries: each stall is time
/// passing on every clock.
private let exhaustingStalls: [Duration] = [.seconds(8), .seconds(8), .seconds(8), .seconds(8)]

/// How many rows `node`'s event log holds.
private func eventCount(of node: GuardedNode) throws -> Int64 {
  try node.database.withConnection { connection in
    try connection.row("SELECT count(*) FROM clock_events") { try $0.integer(0) } ?? 0
  }
}

/// A starved process whose readings alternate between running out of tries and coming back within the spread limit
/// flaps between `unconfirmed` and `ok` at each pair: 100 such pairs add one spell to the event log, two rows,
/// whether each change is written at the next reading or all of them at once.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aLongFlappingSpellAddsABoundedNumberOfRows(writtenAtEachReading: Bool) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  let before = try eventCount(of: node)
  for _ in 1...100 {
    node.reads.stall(exhaustingStalls, .afterReading)
    _ = node.now
    if writtenAtEachReading { _ = try node.clockGuard.checkpoint() }
    _ = node.now
    if writtenAtEachReading { _ = try node.clockGuard.checkpoint() }
  }
  _ = try node.clockGuard.checkpoint()

  let added = try eventCount(of: node) - before
  #expect(added == 2)
}

// Clock migration 2 adds `exhausted_readings` to the event log, for the spells of flaps it coalesces, and lets the
// latest row of a spell be updated as a later flap of it. It only adds: every row a node wrote before it reads as it
// did, with the new column NULL. An older engine refuses the migrated database as written by a newer engine; going
// back is by the snapshot taken before the migration.

/// A node database of the release before clock migration 2: the replay store and clock migration 1.
private let releaseBeforeClockSpells = DatabaseKind(
  name: clockNodeKind.name, applicationID: clockNodeKind.applicationID,
  migrations: clockNodeKind.migrations.filter { $0.component != "clock" || $0.version == 1 })

/// Each row of `database`'s event log, every column clock migration 1 made, as SQL literals.
private func versionOneRows(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      """
      SELECT quote(sequence) || ' ' || quote(at) || ' ' || quote(event) || ' ' || quote(high_water) || ' '
        || quote(from_state) || ' ' || quote(to_state) || ' ' || quote(seconds) || ' '
        || quote(replaced_high_water) || ' ' || quote(reset_object) || ' ' || quote(reset_hash)
      FROM clock_events ORDER BY sequence
      """
    ) { try $0.text(0) }
  }
}

private func appliedClockMigrations(of database: Database) throws -> [Int64] {
  try database.withConnection { connection in
    try connection.rows("SELECT version FROM schema_migrations WHERE component = 'clock' ORDER BY version") {
      try $0.integer(0)
    }
  }
}

/// A node of the release before, whose log holds a start, a step back to `holding` and the return to `ok`, and a
/// flap of an exhausted reading, all written.
private func releaseBeforeClockSpellsNode(in directory: TemporaryDirectory, system: ManualClock) throws
  -> [String]
{
  let node = try GuardedNode(in: directory, system: system, kind: releaseBeforeClockSpells)
  node.pass(10)
  node.step(-3)
  node.pass(5)
  node.reads.stall(exhaustingStalls, .afterReading)
  _ = node.now
  _ = node.now
  _ = try node.clockGuard.flush()
  return try versionOneRows(of: node.database)
}

/// The migration upgrades a database of the release before with rows in its log: each reads as it did, with
/// `exhausted_readings` NULL, after a snapshot taken before the migration.
@Test(.timeLimit(.minutes(1))) func clockMigrationTwoKeepsEveryRowOfTheReleaseBefore() throws {
  let directory = try TemporaryDirectory()
  let rows = try releaseBeforeClockSpellsNode(in: directory, system: ManualClock(Fleet.start))
  #expect(rows.count == 5)

  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 100)
  #expect(try Snapshots.list(clockNodeKind, in: directory.path).count == 1)
  #expect(try appliedClockMigrations(of: database) == [1, 2])
  #expect(try versionOneRows(of: database) == rows)
  let counted = try database.withConnection { connection in
    try connection.rows("SELECT quote(exhausted_readings) FROM clock_events ORDER BY sequence") {
      try $0.text(0)
    }
  }
  #expect(counted == Array(repeating: "NULL", count: rows.count))
}

/// A new database gets both clock migrations, in order.
@Test(.timeLimit(.minutes(1))) func aNewNodeDatabaseGetsBothClockMigrations() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start)
  #expect(try appliedClockMigrations(of: database) == [1, 2])
  #expect(try Snapshots.list(clockNodeKind, in: directory.path).isEmpty)
}

/// The release before refuses a database clock migration 2 has been applied to, as written by a newer engine, and
/// changes nothing in it (docs/operations.md, "Going back to an older engine").
@Test(.timeLimit(.minutes(1))) func theReleaseBeforeRefusesADatabaseWithClockMigrationTwo() throws {
  let directory = try TemporaryDirectory()
  _ = try releaseBeforeClockSpellsNode(in: directory, system: ManualClock(Fleet.start))
  let migrated = try versionOneRows(
    of: try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 100))

  #expect(throws: StorageError.schemaNewerThanEngine(component: "clock", version: 2)) {
    try StateDatabase.open(releaseBeforeClockSpells, in: directory.path, at: Fleet.start + 200)
  }
  let reopened = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 300)
  #expect(try versionOneRows(of: reopened) == migrated)
}

/// Going back: the snapshot taken before the migration, restored over the migrated database, opens in the release
/// before. It keeps every row it held, and the restore carries the live mark, the greater, with a `restored` event;
/// what was written since the snapshot, the new column with it, is gone, as with any restore.
@Test(.timeLimit(.minutes(1))) func goingBackFromClockMigrationTwoIsByThePreMigrationSnapshot() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let rows = try releaseBeforeClockSpellsNode(in: directory, system: system)
  let liveMark: Int64
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(30)
    _ = try node.clockGuard.flush()
    liveMark = try #require(try node.storedMark()).highWater
  }
  let snapshot = try #require(try Snapshots.list(clockNodeKind, in: directory.path).first)

  _ = try Snapshots.restore(
    releaseBeforeClockSpells, in: directory.path, snapshot: snapshot, at: system.unixSeconds)

  let back = try StateDatabase.open(releaseBeforeClockSpells, in: directory.path, at: system.unixSeconds)
  #expect(try appliedClockMigrations(of: back) == [1])
  let restored = try versionOneRows(of: back)
  #expect(Array(restored.prefix(rows.count)) == rows)
  #expect(restored.count == rows.count + 1)
  #expect(restored.last?.contains("'restored'") == true)
  let mark = try back.withConnection { connection in
    try connection.row("SELECT high_water FROM clock_mark WHERE slot = 1") { try $0.integer(0) }
  }
  #expect(mark == liveMark)
  let columns = try back.withConnection { connection in
    try connection.rows("SELECT name FROM pragma_table_info('clock_events')") { try $0.text(0) }
  }
  #expect(!columns.contains("exhausted_readings"))
}

/// After clock migration 2, the event log still refuses every update but one: of its latest row, the latest of a spell
/// that began with the row before it, as a later change to or from `unconfirmed`, no earlier and counting no fewer.
/// `exhausted_readings` is only ever a positive count on a state change.
@Test(.timeLimit(.minutes(1))) func theEventLogRefusesEveryUpdateButASpellsLatestFlap() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply(ClockMarkStore.migrations, to: connection, at: Fleet.start)
  try connection.execute(
    """
    INSERT INTO clock_events (at, event, high_water, to_state) VALUES (10, 'started', 10, 'ok');
    INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings)
      VALUES (20, 'state_changed', 20, 'ok', 'unconfirmed', 0, 1);
    INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings)
      VALUES (21, 'state_changed', 21, 'unconfirmed', 'ok', 0, 1);
    """)
  let refused: [StaticString] = [
    "UPDATE clock_events SET at = 30 WHERE sequence = 1",
    "UPDATE clock_events SET exhausted_readings = 2 WHERE sequence = 2",
    "UPDATE clock_events SET exhausted_readings = NULL WHERE sequence = 3",
    "UPDATE clock_events SET at = 19 WHERE sequence = 3",
    "UPDATE clock_events SET event = 'stepped_forward', from_state = NULL, to_state = NULL WHERE sequence = 3",
    "UPDATE clock_events SET from_state = 'ok', to_state = 'holding' WHERE sequence = 3",
    "UPDATE clock_events SET from_state = 'unconfirmed', to_state = 'holding' WHERE sequence = 3",
    "UPDATE clock_events SET from_state = 'unconfirmed', to_state = 'unconfirmed' WHERE sequence = 3",
    "UPDATE clock_events SET high_water = 20 WHERE sequence = 3",
    "UPDATE clock_events SET sequence = 4 WHERE sequence = 3",
    "DELETE FROM clock_events WHERE sequence = 3",
  ]
  for sql in refused {
    #expect(throws: (any Error).self, "\(sql)") { try connection.execute(sql) }
  }
  try connection.execute(
    """
    UPDATE clock_events SET at = 22, high_water = 22, from_state = 'ok', to_state = 'unconfirmed',
      exhausted_readings = 2
    WHERE sequence = 3
    """)
  try connection.execute(
    "INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds) VALUES (23, 'state_changed', 23, 'unconfirmed', 'ok', 0)"
  )
  #expect(throws: (any Error).self) {
    try connection.execute("UPDATE clock_events SET exhausted_readings = 1 WHERE sequence = 4")
  }
  // A flap whose row before is not the first change of its spell begins one: it is not updated.
  try connection.execute(
    "INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings) VALUES (24, 'state_changed', 24, 'ok', 'unconfirmed', 0, 1)"
  )
  #expect(throws: (any Error).self) {
    try connection.execute(
      "UPDATE clock_events SET at = 25, from_state = 'unconfirmed', to_state = 'ok' WHERE sequence = 5")
  }
  for sql: StaticString in [
    "INSERT INTO clock_events (at, event, high_water, to_state, exhausted_readings) VALUES (24, 'started', 24, 'ok', 1)",
    "INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings) VALUES (24, 'state_changed', 24, 'ok', 'unconfirmed', 0, 0)",
  ] {
    #expect(throws: (any Error).self, "\(sql)") { try connection.execute(sql) }
  }
  let rows = try connection.rows(
    "SELECT at || ' ' || coalesce(from_state, '-') || ' ' || to_state || ' ' || quote(exhausted_readings) FROM clock_events ORDER BY sequence"
  ) { try $0.text(0) }
  #expect(
    rows == [
      "10 - ok NULL", "20 ok unconfirmed 1", "22 ok unconfirmed 2", "23 unconfirmed ok NULL",
      "24 ok unconfirmed 1",
    ])
}
