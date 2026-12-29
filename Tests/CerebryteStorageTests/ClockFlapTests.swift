import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

/// Stalls of each of a reading's samples past the spread limit, so the reading runs out of tries: each stall is time
/// passing on every clock.
private let exhaustingStalls: [Duration] = [.seconds(8), .seconds(8), .seconds(8), .seconds(8)]

extension GuardedNode {
  /// A reading that runs out of tries, making the node `unconfirmed`.
  func exhaustedReading() {
    reads.stall(exhaustingStalls, .afterReading)
    _ = clockGuard.clock.now()
  }
}

/// How many rows `database`'s event log holds.
private func eventCount(of database: Database) throws -> Int64 {
  try database.withConnection { connection in
    try connection.row("SELECT count(*) FROM clock_events") { try $0.integer(0) } ?? 0
  }
}

/// The open spell `database` holds as "began_from at from to changes count", nil when none is open.
private func openSpell(of database: Database) throws -> String? {
  try database.withConnection { connection in
    try connection.row(
      """
      SELECT began_from || ' ' || at || ' ' || from_state || ' ' || to_state || ' ' || changes || ' '
        || exhausted_readings
      FROM clock_spell
      """
    ) { try $0.text(0) }
  }
}

private func tables(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT name FROM sqlite_schema WHERE type = 'table'") { try $0.text(0) }
  }
}

/// A starved process whose readings alternate between running out of tries and coming back within the spread limit
/// flaps between `unconfirmed` and `ok` at each pair. 100 such pairs add one row to the event log while the spell is
/// open, its first change, whether each change is written at the next reading or all of them at once; the spell's
/// row holds the rest. The next start closes it: its summary, the latest change with the 100 readings that ran out of
/// tries, is the second row, before the start's `started`.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aLongFlappingSpellAddsTwoRows(writtenAtEachReading: Bool) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let before: Int64
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(10)
    _ = try node.clockGuard.checkpoint()
    before = try eventCount(of: node.database)
    for _ in 1...100 {
      node.exhaustedReading()
      if writtenAtEachReading { _ = try node.clockGuard.checkpoint() }
      _ = node.now
      if writtenAtEachReading { _ = try node.clockGuard.checkpoint() }
    }
    _ = try node.clockGuard.checkpoint()
    #expect(try eventCount(of: node.database) - before == 1)
    #expect(try openSpell(of: node.database)?.hasPrefix("ok ") == true)
    #expect(try openSpell(of: node.database)?.hasSuffix(" unconfirmed ok 200 100") == true)
  }
  let node = try GuardedNode(in: directory, system: system)
  _ = try node.clockGuard.checkpoint()
  let added = try spellRows(of: node.database).dropFirst(Int(before)).map {
    $0.split(separator: " ").dropFirst().prefix(4).joined(separator: " ")
  }
  #expect(added.count == 3)
  #expect(added.prefix(2) == ["state_changed ok unconfirmed 1", "state_changed unconfirmed ok 100"])
  #expect(added.last?.hasPrefix("started") == true)
  #expect(try openSpell(of: node.database) == nil)
}

// Clock migration 2 adds `exhausted_readings` to the event log, for the summary of a spell of flaps, and the
// `clock_spell` table that holds the spell while it is open. It only adds, and leaves the event log's triggers as
// they were: every row a node wrote before it reads as it did, with the new column NULL. An older engine refuses the
// migrated database as written by a newer engine; going back is by the snapshot taken before the migration.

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
  #expect(try appliedClockMigrations(of: database) == [1, 2, 3])
  #expect(try versionOneRows(of: database) == rows)
  let counted = try database.withConnection { connection in
    try connection.rows("SELECT quote(exhausted_readings) FROM clock_events ORDER BY sequence") {
      try $0.text(0)
    }
  }
  #expect(counted == Array(repeating: "NULL", count: rows.count))
  #expect(try openSpell(of: database) == nil)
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
/// what was written since the snapshot, the new column and table with it, is gone, as with any restore.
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
  #expect(try !tables(of: back).contains("clock_spell"))
}

/// After clock migrations 2 and 3, the second adding `clock_spell` and the third rebuilding the event log, every clock
/// trigger but `clock_spell`'s own is exactly as clock migration 1 made it: the event log's, and the mark's that read
/// the log. The log refuses every update, replace and delete, as before, a `step_adopted` row's included.
/// `exhausted_readings` is only ever a positive count on a state change, and `step_adopted` carries its `seconds`
/// and no state.
@Test(.timeLimit(.minutes(1))) func theEventLogStaysAppendOnly() throws {
  let triggers = { (connection: Connection) in
    try connection.rows(
      """
      SELECT name || ': ' || sql FROM sqlite_schema
      WHERE type = 'trigger' AND name GLOB 'clock_*' AND name NOT GLOB 'clock_spell_*' ORDER BY name
      """
    ) { try $0.text(0) }
  }
  let first = try Connection.openInMemory()
  try Migrator.apply(Array(ClockMarkStore.migrations.prefix(1)), to: first, at: Fleet.start)
  let connection = try Connection.openInMemory()
  try Migrator.apply(ClockMarkStore.migrations, to: connection, at: Fleet.start)
  #expect(try triggers(connection) == triggers(first))
  #expect(try triggers(first).contains { $0.hasPrefix("clock_mark") })
  #expect(try triggers(first).contains { $0.hasPrefix("clock_events") })
  #expect(try appendOnlyTables(in: connection) == ["clock_events", "clock_mark"])

  try connection.execute(
    """
    INSERT INTO clock_events (at, event, high_water, to_state) VALUES (10, 'started', 10, 'ok');
    INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings)
      VALUES (20, 'state_changed', 20, 'ok', 'unconfirmed', 0, 1);
    INSERT INTO clock_events (at, event, high_water, seconds) VALUES (30, 'step_adopted', 1030, 1000);
    """)
  let refused: [StaticString] = [
    "UPDATE clock_events SET exhausted_readings = 2 WHERE sequence = 2",
    "UPDATE clock_events SET seconds = 1 WHERE sequence = 3",
    "DELETE FROM clock_events WHERE sequence = 3",
    "INSERT INTO clock_events (at, event, high_water) VALUES (40, 'step_adopted', 40)",
    "INSERT INTO clock_events (at, event, high_water, to_state, seconds) VALUES (40, 'step_adopted', 40, 'ok', 1)",
    "INSERT INTO clock_events (at, event, high_water, from_state, seconds) VALUES (40, 'step_adopted', 40, 'unconfirmed', 1)",
    "INSERT INTO clock_events (at, event, high_water, seconds) VALUES (40, 'step_adopted_again', 40, 1)",
    "UPDATE clock_events SET at = 30",
    "UPDATE OR REPLACE clock_events SET sequence = 1 WHERE sequence = 2",
    "INSERT OR REPLACE INTO clock_events (sequence, at, event, high_water, to_state) VALUES (2, 0, 'started', 0, 'ok')",
    "DELETE FROM clock_events WHERE sequence = 2",
    "INSERT INTO clock_events (at, event, high_water, to_state, exhausted_readings) VALUES (24, 'started', 24, 'ok', 1)",
    "INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings) VALUES (24, 'state_changed', 24, 'ok', 'unconfirmed', 0, 0)",
  ]
  for sql in refused {
    #expect(throws: (any Error).self, "\(sql)") { try connection.execute(sql) }
  }
  let rows = try connection.rows(
    "SELECT at || ' ' || event || ' ' || quote(exhausted_readings) FROM clock_events ORDER BY sequence"
  ) { try $0.text(0) }
  #expect(rows == ["10 started NULL", "20 state_changed 1", "30 step_adopted NULL"])
}

/// `clock_spell` holds one open spell at most, and its first row, the state it began from, its time, mark and counts
/// never go back; its states are the spell's two, one of them `unconfirmed`. Its row may move on, and be cleared.
@Test(.timeLimit(.minutes(1))) func theOpenSpellIsOneRowThatNeverGoesBack() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply(ClockMarkStore.migrations, to: connection, at: Fleet.start)
  try connection.execute(
    """
    INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, seconds, changes,
      exhausted_readings)
    VALUES (1, 7, 'ok', 20, 20, 'ok', 'unconfirmed', 0, 1, 1)
    """)
  let refused: [StaticString] = [
    "INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, changes, exhausted_readings) VALUES (2, 8, 'ok', 30, 30, 'ok', 'unconfirmed', 1, 1)",
    "INSERT OR REPLACE INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, changes, exhausted_readings) VALUES (1, 8, 'ok', 30, 30, 'ok', 'unconfirmed', 1, 1)",
    "UPDATE clock_spell SET at = 19",
    "UPDATE clock_spell SET high_water = 19",
    "UPDATE clock_spell SET changes = 0",
    "UPDATE clock_spell SET exhausted_readings = 0",
    "UPDATE clock_spell SET first_sequence = 8",
    "UPDATE clock_spell SET began_from = 'holding', from_state = 'holding'",
    "UPDATE clock_spell SET slot = 2",
    "UPDATE clock_spell SET from_state = 'unconfirmed', to_state = 'holding'",
    "UPDATE clock_spell SET from_state = 'unconfirmed'",
  ]
  for sql in refused {
    #expect(throws: (any Error).self, "\(sql)") { try connection.execute(sql) }
  }
  #expect(
    throws: (any Error).self,
    performing: {
      try connection.execute(
        "INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, changes, exhausted_readings) VALUES (1, 8, 'unconfirmed', 30, 30, 'unconfirmed', 'ok', 1, 1)"
      )
    })
  try connection.execute(
    "UPDATE clock_spell SET at = 21, high_water = 21, from_state = 'unconfirmed', to_state = 'ok', changes = 2"
  )
  let spell = try connection.row(
    "SELECT first_sequence || ' ' || at || ' ' || to_state || ' ' || changes || ' ' || exhausted_readings FROM clock_spell"
  ) { try $0.text(0) }
  #expect(spell == "7 21 ok 2 1")
  try connection.execute("DELETE FROM clock_spell")
  #expect(try connection.row("SELECT count(*) FROM clock_spell") { try $0.integer(0) } == 0)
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

/// A spell opens with its first change into `unconfirmed`, appended at once and counting one. Each later change
/// between `unconfirmed` and the state the spell began from, from the state it is in, no earlier and with a mark no
/// lower, moves its open row on, a change into `unconfirmed` counted. Any other event closes it, as does a return to
/// another state, a change from a state it is not in, or one earlier or with a lower mark: its summary, its latest
/// change and count, is appended
/// before what closed it, and none when its first change is all it holds. The same rows come of each change written
/// at once as of all written together.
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
    flap(.unconfirmed, .ok, at: 26, highWater: 24), flap(.ok, .unconfirmed, at: 27),
    flap(.unconfirmed, .ok, at: 28), flap(.unconfirmed, .ok, at: 29),
  ]
  let store = ClockMarkStore(database: database)
  let reading = MarkReading(system: TimeInterval(Fleet.start), boot: nil, drift: 0)
  for batch in writtenOneByOne ? events.map({ [$0] }) : [events] {
    try store.record(batch, raisingMarkTo: Fleet.start, at: reading)
  }
  #expect(
    try spellRows(of: database) == [
      "10 state_changed ok unconfirmed 1", "14 state_changed ok unconfirmed 3", "15 stepped_forward",
      "16 state_changed unconfirmed ok", "17 state_changed ok unconfirmed 1",
      "18 state_changed unconfirmed holding",
      "19 state_changed holding unconfirmed 1", "21 state_changed holding unconfirmed 2",
      "20 state_changed unconfirmed holding", "22 state_changed holding ok",
      "23 state_changed ok unconfirmed 1",
      "25 state_changed ok unconfirmed 2", "26 state_changed unconfirmed ok",
      "27 state_changed ok unconfirmed 1",
      "28 state_changed unconfirmed ok 1", "29 state_changed unconfirmed ok",
    ])
  #expect(try openSpell(of: database) == nil)
}

/// A close that fails part way, after the summary is appended and before the spell is cleared, leaves nothing done:
/// no summary, the spell still open, and the start's events still to write. The next write closes it with exactly one
/// summary, before `started`. The flush that ended the first run read the clock once more, within the spread limit,
/// so the spell it wrote ends `ok`.
@Test(.timeLimit(.minutes(1))) func aCloseThatFailsPartWayLeavesNothingHalfDone() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(10)
    node.exhaustedReading()
    _ = node.now
    node.exhaustedReading()
    _ = try node.clockGuard.flush()
  }
  let node = try GuardedNode(in: directory, system: system)
  let rows = try spellRows(of: node.database)
  let spell = try openSpell(of: node.database)
  #expect(spell.map { $0.split(separator: " ").dropFirst(2).joined(separator: " ") } == "unconfirmed ok 4 2")
  // The fault: clearing the spell, the step after its summary is appended, is refused.
  try node.database.withConnection { connection in
    try connection.execute(
      "CREATE TRIGGER fault_after_summary BEFORE DELETE ON clock_spell BEGIN SELECT RAISE(ABORT, 'fault'); END"
    )
  }
  #expect(throws: (any Error).self) { try node.clockGuard.checkpoint() }
  #expect(try spellRows(of: node.database) == rows)
  #expect(try openSpell(of: node.database) == spell)

  try node.database.withConnection { try $0.execute("DROP TRIGGER fault_after_summary") }
  _ = try node.clockGuard.checkpoint()
  let added = try spellRows(of: node.database).dropFirst(rows.count)
  #expect(
    added.first.map { $0.split(separator: " ").dropFirst().joined(separator: " ") }
      == "state_changed unconfirmed ok 2")
  #expect(added.dropFirst().first?.contains(" started ") == true)
  #expect(added.filter { $0.hasSuffix(" 2") && $0.contains("state_changed") }.count == 1)
  #expect(try openSpell(of: node.database) == nil)
}

/// A restore closes the open spell of the database it restores, as of the snapshot, appending its summary before the
/// `restored` event; the replaced database's own spell goes with everything else it recorded since the snapshot.
@Test(.timeLimit(.minutes(1))) func aRestoreClosesTheRestoredDatabasesOwnOpenSpell() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let snapshot: String
  let atSnapshot: [String]
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(10)
    node.exhaustedReading()
    _ = node.now
    node.exhaustedReading()
    _ = try node.clockGuard.flush()
    atSnapshot = try spellRows(of: node.database)
    snapshot = try node.database.withConnection { connection in
      try Snapshots.take(
        of: connection, kind: clockNodeKind, in: directory.path, label: "spell", at: system.unixSeconds)
    }
    _ = node.now
    node.exhaustedReading()
    _ = node.now
    _ = try node.clockGuard.flush()
    #expect(try openSpell(of: node.database)?.hasSuffix(" unconfirmed ok 6 3") == true)
  }
  _ = try Snapshots.restore(clockNodeKind, in: directory.path, snapshot: snapshot, at: system.unixSeconds)

  let restored = try StateDatabase.open(clockNodeKind, in: directory.path, at: system.unixSeconds)
  let rows = try spellRows(of: restored)
  #expect(Array(rows.prefix(atSnapshot.count)) == atSnapshot)
  let added = rows.dropFirst(atSnapshot.count)
  #expect(added.count == 2)
  #expect(
    Array(added.map { $0.split(separator: " ").dropFirst().joined(separator: " ") }) == [
      "state_changed unconfirmed ok 2", "restored",
    ])
  #expect(added.last?.hasSuffix(" restored") == true)
  #expect(try openSpell(of: restored) == nil)
}

/// A reset applied while a spell is open closes it, the summary before `reset_applied`.
@Test(.timeLimit(.minutes(1))) func aResetClosesTheOpenSpellFirst() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  corrected.node.exhaustedReading()
  _ = corrected.node.now
  #expect(corrected.node.state == .behind)
  try corrected.apply(try corrected.reset())
  let rows = try spellRows(of: corrected.node.database).suffix(3)
  #expect(
    Array(rows.map { $0.split(separator: " ").dropFirst().joined(separator: " ") }) == [
      "state_changed behind unconfirmed 1", "state_changed unconfirmed behind 1",
      "reset_applied behind quarantined",
    ])
  #expect(try openSpell(of: corrected.node.database) == nil)
}
