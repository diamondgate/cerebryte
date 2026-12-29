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
/// whether each change is written at the next reading or all of them at once. The first is the spell's first change,
/// the second its latest, counting its 100 exhausted readings.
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
  let spell = try spellRows(of: node.database).suffix(2).map {
    $0.split(separator: " ").dropFirst().joined(separator: " ")
  }
  #expect(spell == ["state_changed ok unconfirmed 1", "state_changed unconfirmed ok 100"])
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

/// A node database of the release before, whose log holds a start, a step back to `holding` and the return to `ok`,
/// and a flap of an exhausted reading, as that release wrote them: every column but the new one.
private func releaseBeforeClockSpellsDatabase(in directory: TemporaryDirectory) throws -> [String] {
  let database = try StateDatabase.open(releaseBeforeClockSpells, in: directory.path, at: Fleet.start)
  try database.withConnection { connection in
    try connection.execute(
      """
      INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds) VALUES
        (100, 'started', 100, NULL, 'ok', NULL),
        (107, 'state_changed', 110, 'ok', 'holding', 3),
        (115, 'state_changed', 115, 'holding', 'ok', 0),
        (147, 'state_changed', 115, 'ok', 'unconfirmed', 0),
        (147, 'state_changed', 147, 'unconfirmed', 'ok', 0)
      """)
  }
  return try versionOneRows(of: database)
}

/// The migration upgrades a database of the release before with rows in its log: each reads as it did, with
/// `exhausted_readings` NULL, after a snapshot taken before the migration.
@Test(.timeLimit(.minutes(1))) func clockMigrationTwoKeepsEveryRowOfTheReleaseBefore() throws {
  let directory = try TemporaryDirectory()
  let rows = try releaseBeforeClockSpellsDatabase(in: directory)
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
  _ = try releaseBeforeClockSpellsDatabase(in: directory)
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
  let rows = try releaseBeforeClockSpellsDatabase(in: directory)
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

/// A change of state a reading that ran out of tries caused, or that the next reading within the spread limit ended.
private func flap(_ from: ClockState, _ to: ClockState, at: Int64, highWater: Int64? = nil) -> ClockEvent {
  var changed = ClockEvent(
    kind: .stateChanged, at: at, highWater: highWater ?? at, from: from, to: to, seconds: 0,
    replacedHighWater: nil)
  changed.byExhaustedReading = true
  return changed
}

/// Each row of `database`'s event log as "at event from to count", leaving out what it does not have.
private func spellRows(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      "SELECT at, event, from_state, to_state, exhausted_readings FROM clock_events ORDER BY sequence"
    ) { row in
      [
        String(try row.integer(0)), try row.text(1), try row.optionalText(2), try row.optionalText(3),
        try row.optionalInteger(4).map(String.init),
      ].compactMap { $0 }.joined(separator: " ")
    }
  }
}

/// A spell is its first change into `unconfirmed` and its latest row, which each later flap between `unconfirmed`
/// and the state the spell began from becomes, a flap into `unconfirmed` counted. It ends at any other event, at a
/// return to another state, and at a flap earlier than its latest or with a lower mark; whatever follows begins
/// anew. The same rows come
/// of each change written at once as of all written together.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aSpellEndsAtAnyOtherEventOrAReturnElsewhere(writtenOneByOne: Bool) throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start)
  let events = [
    flap(.ok, .unconfirmed, at: 10), flap(.unconfirmed, .ok, at: 11), flap(.ok, .unconfirmed, at: 12),
    flap(.unconfirmed, .ok, at: 13), flap(.ok, .unconfirmed, at: 14),
    ClockEvent(
      kind: .steppedForward, at: 15, highWater: 15, from: nil, to: nil, seconds: 5, replacedHighWater: nil),
    flap(.unconfirmed, .ok, at: 16), flap(.ok, .unconfirmed, at: 17), flap(.unconfirmed, .holding, at: 18),
    flap(.holding, .unconfirmed, at: 19), flap(.unconfirmed, .holding, at: 20),
    flap(.holding, .unconfirmed, at: 21), flap(.unconfirmed, .holding, at: 20, highWater: 21),
    ClockEvent(
      kind: .stateChanged, at: 22, highWater: 22, from: .holding, to: .ok, seconds: 0, replacedHighWater: nil),
    flap(.ok, .unconfirmed, at: 23), flap(.unconfirmed, .ok, at: 24), flap(.ok, .unconfirmed, at: 25),
    flap(.unconfirmed, .ok, at: 26, highWater: 24),
  ]
  let store = ClockMarkStore(database: database)
  let reading = MarkReading(system: TimeInterval(Fleet.start), boot: nil, drift: 0)
  for batch in writtenOneByOne ? events.map({ [$0] }) : [events] {
    try store.record(batch, raisingMarkTo: Fleet.start, at: reading)
  }
  #expect(
    try spellRows(of: database) == [
      "10 state_changed ok unconfirmed 1", "14 state_changed ok unconfirmed 3", "15 stepped_forward",
      "16 state_changed unconfirmed ok 1", "17 state_changed ok unconfirmed 1",
      "18 state_changed unconfirmed holding 1", "19 state_changed holding unconfirmed 1",
      "21 state_changed holding unconfirmed 2", "20 state_changed unconfirmed holding 1",
      "22 state_changed holding ok", "23 state_changed ok unconfirmed 1", "25 state_changed ok unconfirmed 2",
      "26 state_changed unconfirmed ok 1",
    ])
}

/// The store folds a flap only where the trigger allows it, so a write never fails on the trigger: a latest row whose
/// row before carries a count but is no change into `unconfirmed`, which no engine writes, is no spell's latest, and
/// the flap after it is appended.
@Test(.timeLimit(.minutes(1))) func aFlapAfterARowNoSpellBeginsWithIsAppended() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start)
  try database.withConnection { connection in
    try connection.execute(
      """
      INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings) VALUES
        (10, 'state_changed', 10, 'ok', 'holding', 0, 1),
        (11, 'state_changed', 11, 'ok', 'unconfirmed', 0, 1)
      """)
  }
  try ClockMarkStore(database: database).record(
    [flap(.unconfirmed, .ok, at: 12)], raisingMarkTo: Fleet.start,
    at: MarkReading(system: TimeInterval(Fleet.start), boot: nil, drift: 0))
  #expect(
    try spellRows(of: database) == [
      "10 state_changed ok holding 1", "11 state_changed ok unconfirmed 1",
      "12 state_changed unconfirmed ok 1",
    ])
}
