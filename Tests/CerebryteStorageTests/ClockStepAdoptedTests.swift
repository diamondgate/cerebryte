import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

/// Each row of `database`'s event log as "event seconds high_water from to", leaving out what it does not have.
private func adoptionRows(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      "SELECT event, seconds, high_water, from_state, to_state FROM clock_events ORDER BY sequence"
    ) { row in
      [
        try row.text(0), try row.optionalInteger(1).map(String.init), String(try row.integer(2)),
        try row.optionalText(3), try row.optionalText(4),
      ].compactMap { $0 }.joined(separator: " ")
    }
  }
}

/// A forward step past the limit, held for the settle, is adopted with its size: a `step_adopted` row whose
/// `seconds` is how far the mark jumped at the adoption, then the change back to `ok`.
@Test(.timeLimit(.minutes(1))) func anAdoptedStepIsRecordedWithTheMarksJump() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start), settings: clockSettings(limit: 5, settle: 120))
  node.pass(10)
  node.step(1000)
  node.pass(119)
  _ = try node.clockGuard.flush()
  let held = try #require(try node.storedMark()).highWater
  node.pass(1)
  #expect(node.state == .ok)
  _ = try node.clockGuard.flush()
  let adopted = try #require(try node.storedMark()).highWater

  #expect(adopted - held == 1001)
  #expect(
    try adoptionRows(of: node.database).suffix(2) == [
      "step_adopted \(adopted - held) \(adopted)", "state_changed 0 \(adopted) unconfirmed ok",
    ])
}

/// Creeping steps caught once they add up to the limit settle as one step, and their adoption is recorded alike.
@Test(.timeLimit(.minutes(1))) func adoptedCreepingStepsAreRecordedWithTheMarksJump() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(64)
  node.step(seconds: 4.9)
  node.pass(64)
  node.step(seconds: 4.9)
  #expect(try node.clockGuard.flush().map(\.kind) == [.started, .driftDetected, .stateChanged])
  node.pass(119)
  _ = try node.clockGuard.flush()
  let held = try #require(try node.storedMark()).highWater
  node.pass(1)
  #expect(node.state == .ok)
  _ = try node.clockGuard.flush()
  let adopted = try #require(try node.storedMark()).highWater

  #expect(adopted - held == 10)
  #expect(
    try adoptionRows(of: node.database).suffix(2) == [
      "step_adopted \(adopted - held) \(adopted)", "state_changed 0 \(adopted) unconfirmed ok",
    ])
}

/// A step adopted while the node is quarantined is recorded alone: the node stays `quarantined`, so the adoption makes
/// no change of state, and no `state_changed` follows it.
@Test(.timeLimit(.minutes(1))) func aStepAdoptedDuringAQuarantineIsRecordedWithNoStateChange() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let node = corrected.node
  try corrected.apply(try corrected.reset())
  node.step(1000)
  #expect(node.state == .quarantined)
  #expect(try node.clockGuard.flush().map(\.kind) == [.steppedForward])
  node.pass(119)
  _ = try node.clockGuard.flush()
  let held = try #require(try node.storedMark()).highWater
  node.pass(1)
  #expect(node.state == .quarantined)
  #expect(try node.clockGuard.flush().map(\.kind) == [.stepAdopted])
  let adopted = try #require(try node.storedMark()).highWater

  #expect(adopted - held == 1001)
  #expect(try adoptionRows(of: node.database).last == "step_adopted \(adopted - held) \(adopted)")
  #expect(
    try node.events().suffix(3) == ["reset_applied behind quarantined", "stepped_forward", "step_adopted"])
}

/// An adoption is logged `clock_step_adopted`, info, with how far the mark jumped and the mark, before the change back
/// to `ok` it makes; it raises nothing, as the step it adopts already did.
@Test(.timeLimit(.minutes(1))) func anAdoptionIsLoggedBeforeItsChangeAndRaisesNothing() {
  var report = ClockReport(settings: .defaults)
  let adopted = ClockEvent(
    kind: .stepAdopted, at: Fleet.start, highWater: Fleet.start, from: nil, to: nil, seconds: 1001,
    replacedHighWater: nil)
  let changed = ClockEvent(
    kind: .stateChanged, at: Fleet.start, highWater: Fleet.start, from: .unconfirmed, to: .ok, seconds: 0,
    replacedHighWater: nil)
  let (lines, alerts) = report.report([adopted, changed], at: .zero)
  #expect(
    lines.map(\.token) == ["clock_step_adopted", "clock_state_changed"])
  #expect(
    lines.first
      == ClockReport.Line(
        token: "clock_step_adopted", isWarning: false,
        metadata: ["step_seconds": "1001", "high_water": "\(Fleet.start)"]))
  #expect(alerts.isEmpty)
}

/// Each adoption is counted under its own kind, the change it makes under `state_changed`.
@Test(.timeLimit(.minutes(1))) func anAdoptionIsCountedUnderItsOwnKind() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start), settings: clockSettings(limit: 5, settle: 120))
  let metrics = MetricRegistry.forTests()
  node.pass(10)
  node.step(1000)
  metrics.countClockEvents(try node.clockGuard.checkpoint())
  node.pass(120)
  #expect(node.state == .ok)
  metrics.countClockEvents(try node.clockGuard.flush())
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "step_adopted"]) == 1)
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "stepped_forward"]) == 1)
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "state_changed"]) == 2)
}

// Clock migration 3 rebuilds the event log with `step_adopted` among its kinds: SQLite cannot change a CHECK. Every row
// is kept with its sequence, every CHECK and trigger is as it was, and an older engine refuses the migrated database
// as written by a newer engine; going back is by the snapshot taken before the migration.

/// A node database of the release before clock migration 3: the replay store and clock migrations 1 and 2.
private let releaseBeforeStepAdopted = DatabaseKind(
  name: clockNodeKind.name, applicationID: clockNodeKind.applicationID,
  migrations: clockNodeKind.migrations.filter { $0.component != "clock" || $0.version <= 2 })

/// The kinds the event log took before clock migration 3.
private let kindsBeforeStepAdopted: Set<String> = [
  "started", "state_changed", "stepped_forward", "start_unconfirmed", "reset_applied", "quarantine_completed",
  "restored", "step_vetoed", "drift_detected",
]

/// Each row of the event log and of the open spell, every column, as SQL literals: a blob as its bytes in hex.
private func everyRow(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      """
      SELECT quote(sequence) || ' ' || quote(at) || ' ' || quote(event) || ' ' || quote(high_water) || ' '
        || quote(from_state) || ' ' || quote(to_state) || ' ' || quote(seconds) || ' '
        || quote(replaced_high_water) || ' ' || quote(reset_object) || ' ' || quote(reset_hash) || ' '
        || quote(exhausted_readings)
      FROM clock_events ORDER BY sequence
      """
    ) { try $0.text(0) }
      + connection.rows(
        """
        SELECT 'spell ' || quote(slot) || ' ' || quote(first_sequence) || ' ' || quote(began_from) || ' '
          || quote(at) || ' ' || quote(high_water) || ' ' || quote(from_state) || ' ' || quote(to_state) || ' '
          || quote(seconds) || ' ' || quote(changes) || ' ' || quote(exhausted_readings)
        FROM clock_spell
        """
      ) { try $0.text(0) }
  }
}

/// Everything `database` holds: each schema object's SQL, each row of the clock tables and each migration applied.
private func everything(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      """
      SELECT type || ' ' || name || ' ' || tbl_name || ': ' || coalesce(sql, '') FROM sqlite_schema ORDER BY name
      """
    ) { try $0.text(0) }
      + connection.rows(
        """
        SELECT quote(slot) || ' ' || quote(high_water) || ' ' || quote(quarantined) || ' ' || quote(written_at_ms)
          || ' ' || quote(boot_id) || ' ' || quote(boot_elapsed_ms) || ' ' || quote(drift_ms)
        FROM clock_mark
        """
      ) { try $0.text(0) }
      + connection.rows(
        """
        SELECT component || ' ' || version || ' ' || hex(checksum) || ' ' || applied_at FROM schema_migrations
        ORDER BY component, version
        """
      ) { try $0.text(0) }
  } + everyRow(of: database)
}

private func mark(of database: Database) throws -> Int64? {
  try database.withConnection { connection in
    try connection.row("SELECT high_water FROM clock_mark WHERE slot = 1") { try $0.integer(0) }
  }
}

private func appliedClockMigrations(of database: Database) throws -> [Int64] {
  try database.withConnection { connection in
    try connection.rows("SELECT version FROM schema_migrations WHERE component = 'clock' ORDER BY version") {
      try $0.integer(0)
    }
  }
}

/// A node database of the release before, whose log holds a row of each kind it took, a reset's bytes, a closed spell
/// with its summary, and an open spell whose first row is the latest, after a gap in the sequence: every row as that
/// release wrote it.
private func releaseBeforeStepAdoptedDatabase(in directory: TemporaryDirectory) throws -> [String] {
  let database = try StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: Fleet.start)
  try database.withConnection { connection in
    try connection.execute(
      """
      INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, replaced_high_water,
        reset_object, reset_hash, exhausted_readings)
      VALUES
        (100, 'started', 100, NULL, 'ok', NULL, NULL, NULL, NULL, NULL),
        (101, 'stepped_forward', 101, NULL, NULL, 1000, NULL, NULL, NULL, NULL),
        (101, 'state_changed', 101, 'ok', 'unconfirmed', 0, NULL, NULL, NULL, NULL),
        (221, 'step_vetoed', 221, NULL, NULL, 1000, NULL, NULL, NULL, NULL),
        (300, 'drift_detected', 300, NULL, NULL, 6, NULL, NULL, NULL, NULL),
        (400, 'start_unconfirmed', 400, NULL, NULL, 50, NULL, NULL, NULL, NULL),
        (410, 'reset_applied', 350, 'unconfirmed', 'quarantined', NULL, 400, X'00FF7F80',
          X'000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F', NULL),
        (420, 'quarantine_completed', 420, 'quarantined', 'ok', 0, NULL, NULL, NULL, NULL),
        (430, 'restored', 430, NULL, NULL, 0, NULL, NULL, NULL, NULL),
        (440, 'state_changed', 440, 'ok', 'unconfirmed', 0, NULL, NULL, NULL, 1),
        (445, 'state_changed', 445, 'unconfirmed', 'ok', 0, NULL, NULL, NULL, 3);
      INSERT INTO clock_events (sequence, at, event, high_water, from_state, to_state, seconds, exhausted_readings)
      VALUES (40, 460, 'state_changed', 460, 'ok', 'unconfirmed', 0, 1);
      INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, seconds,
        changes, exhausted_readings)
      SELECT 1, max(sequence), 'ok', 470, 470, 'unconfirmed', 'ok', 0, 4, 2 FROM clock_events;
      """)
  }
  return try everyRow(of: database)
}

/// What schema object `name` is in `connection`, or every object but it when `except` is set: type, name, table and
/// SQL, with no page numbers, which a rebuild changes.
private func schema(of connection: Connection, except: Bool = false) throws -> [String] {
  try connection.rows(
    "SELECT type || ' ' || name || ' ' || tbl_name || ': ' || coalesce(sql, '') FROM sqlite_schema ORDER BY name"
  ) { try $0.text(0) }
  .filter { $0.hasPrefix("table clock_events ") != except }
}

/// Clock migration 3 leaves the schema as clock migration 2 made it but for the event log's kinds: every other
/// object's SQL, every trigger's among them, the log's columns and its strictness, with `legacy_alter_table` off, as
/// SQLite builds it by default, and on, as the macOS system library has it. The log's own CHECKs are each as they were, `step_adopted` added to the kinds and its
/// own CHECK added. No table has a foreign key into the log, so the rebuild has none to check.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func clockMigrationThreeChangesOnlyTheEventLogsKinds(legacyAlterTable: Bool) throws {
  let before = try Connection.openInMemory()
  try Migrator.apply(Array(ClockMarkStore.migrations.prefix(2)), to: before, at: Fleet.start)
  let after = try Connection.openInMemory()
  try after.execute(legacyAlterTable ? "PRAGMA legacy_alter_table = ON" : "PRAGMA legacy_alter_table = OFF")
  #expect(try after.row("PRAGMA legacy_alter_table") { try $0.integer(0) } == (legacyAlterTable ? 1 : 0))
  try Migrator.apply(ClockMarkStore.migrations, to: after, at: Fleet.start)

  #expect(try schema(of: after, except: true) == schema(of: before, except: true))
  let triggers = try schema(of: after, except: true).filter { $0.hasPrefix("trigger ") }.map {
    $0.split(separator: " ")[1]
  }
  #expect(
    triggers == [
      "clock_events_no_delete", "clock_events_no_replace", "clock_events_no_update",
      "clock_mark_lowered_only_by_a_reset", "clock_mark_no_delete", "clock_mark_no_replace",
      "clock_mark_quarantined_only_by_its_events", "clock_spell_never_lowered", "clock_spell_no_replace",
    ])
  for query: StaticString in [
    "SELECT cid || ' ' || name || ' ' || type || ' ' || \"notnull\" || ' ' || quote(dflt_value) || ' ' || pk || ' ' || hidden FROM pragma_table_xinfo('clock_events')",
    "SELECT type || ' ' || ncol || ' ' || wr || ' ' || strict FROM pragma_table_list('clock_events')",
    "SELECT name FROM pragma_index_list('clock_events')",
  ] {
    #expect(try after.rows(query) { try $0.text(0) } == before.rows(query) { try $0.text(0) }, "\(query)")
  }
  let foreignKeys: StaticString = """
    SELECT count(*) FROM sqlite_schema, pragma_foreign_key_list(sqlite_schema.name) AS key
    WHERE sqlite_schema.type = 'table' AND key."table" = 'clock_events'
    """
  #expect(try after.row(foreignKeys) { try $0.integer(0) } == 0)

  // Whitespace aside, the log's SQL is migration 2's with the new kind and its CHECK.
  let compact = { (sql: [String]) in sql.joined().filter { !$0.isWhitespace } }
  let old = compact(try schema(of: before).filter { $0.hasPrefix("table clock_events ") })
  let kinds = "'step_vetoed','drift_detected'))"
  #expect(old.components(separatedBy: kinds).count == 2)
  #expect(old.hasSuffix(")STRICT"))
  let expected =
    old.dropLast(")STRICT".count).replacingOccurrences(
      of: kinds, with: "'step_vetoed','drift_detected','step_adopted'))")
    + ",CHECK(event<>'step_adopted'OR(from_stateISNULLANDto_stateISNULLANDsecondsISNOTNULL)))STRICT"
  #expect(compact(try schema(of: after).filter { $0.hasPrefix("table clock_events ") }) == expected)
}

/// The migration upgrades a database of the release before: each row of every kind, the open spell's with it, reads
/// back byte for byte with its sequence, after a snapshot taken before the migration. The spell's first row is still
/// the row it points at, and the mark's triggers that read the log still guard the mark.
@Test(.timeLimit(.minutes(1))) func clockMigrationThreeKeepsEveryRowOfTheReleaseBefore() throws {
  let directory = try TemporaryDirectory()
  let rows = try releaseBeforeStepAdoptedDatabase(in: directory)
  #expect(rows.count == 13)
  #expect(rows.contains { $0.hasPrefix("40 460 'state_changed' ") })

  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 100)
  #expect(try Snapshots.list(clockNodeKind, in: directory.path).count == 1)
  #expect(try appliedClockMigrations(of: database) == [1, 2, 3])
  #expect(try everyRow(of: database) == rows)
  try database.withConnection { connection in
    let kinds = try connection.rows("SELECT DISTINCT event FROM clock_events") { try $0.text(0) }
    #expect(Set(kinds) == kindsBeforeStepAdopted)
    let first = try connection.row(
      "SELECT event, from_state, to_state FROM clock_events WHERE sequence = (SELECT first_sequence FROM clock_spell)"
    ) { "\(try $0.text(0)) \(try $0.text(1)) \(try $0.text(2))" }
    #expect(first == "state_changed ok unconfirmed")
    #expect(throws: (any Error).self) {
      try connection.execute("UPDATE clock_mark SET high_water = high_water - 1 WHERE slot = 1")
    }
    #expect(throws: (any Error).self) {
      try connection.execute("UPDATE clock_mark SET quarantined = 1 WHERE slot = 1")
    }
    try connection.execute(
      "INSERT INTO clock_events (at, event, high_water, seconds) VALUES (480, 'step_adopted', 1480, 1000)")
    #expect(try connection.row("SELECT max(sequence) FROM clock_events") { try $0.integer(0) } == 41)
    #expect(throws: (any Error).self) {
      try connection.execute("DELETE FROM clock_events WHERE sequence = 41")
    }
  }
}

/// A rebuild that fails part-way leaves the database as the release before left it, its triggers with it, and the
/// next open runs it again from the start.
@Test(.timeLimit(.minutes(1))) func aClockMigrationThreeThatFailsLeavesTheDatabaseAsItWasAndRunsAgain() throws
{
  let directory = try TemporaryDirectory()
  let rows = try releaseBeforeStepAdoptedDatabase(in: directory)
  let before = try everything(
    of: try StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: Fleet.start))
  // A table in the way of the rename fails the migration after it has dropped the mark's two triggers.
  try StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: Fleet.start).withConnection {
    connection in
    try connection.execute("CREATE TABLE clock_events_before_step_adopted (sequence INTEGER) STRICT")
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 100)
  }
  do {
    let failed = try StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: Fleet.start + 200)
    #expect(try everything(of: failed).filter { !$0.contains("clock_events_before_step_adopted") } == before)
    try failed.withConnection { connection in
      try connection.execute("DROP TABLE clock_events_before_step_adopted")
    }
  }

  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 300)
  #expect(try appliedClockMigrations(of: database) == [1, 2, 3])
  #expect(try everyRow(of: database) == rows)
}

/// A new database gets every clock migration, in order, with no snapshot.
@Test(.timeLimit(.minutes(1))) func aNewNodeDatabaseGetsEveryClockMigration() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start)
  #expect(try appliedClockMigrations(of: database) == [1, 2, 3])
  #expect(try Snapshots.list(clockNodeKind, in: directory.path).isEmpty)
}

/// The release before refuses a database clock migration 3 has been applied to, as written by a newer engine, and
/// changes nothing in it (docs/operations.md, "Going back to an older engine").
@Test(.timeLimit(.minutes(1))) func theReleaseBeforeRefusesADatabaseWithClockMigrationThree() throws {
  let directory = try TemporaryDirectory()
  _ = try releaseBeforeStepAdoptedDatabase(in: directory)
  let migrated = try everything(
    of: try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 100))
  let snapshots = try Snapshots.list(clockNodeKind, in: directory.path)

  #expect(throws: StorageError.schemaNewerThanEngine(component: "clock", version: 3)) {
    try StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: Fleet.start + 200)
  }
  #expect(try Snapshots.list(clockNodeKind, in: directory.path) == snapshots)
  let reopened = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 300)
  #expect(try everything(of: reopened) == migrated)
}

/// Going back: the snapshot taken before the migration, restored over the migrated database, opens in the release
/// before, its event log as that release made it. It keeps every row it held; the restore closes its open spell, the
/// summary appended, and carries the live mark, the greater, with a `restored` event. What was written since the
/// snapshot, a `step_adopted` row with it, is gone, as with any restore.
@Test(.timeLimit(.minutes(1))) func goingBackFromClockMigrationThreeIsByThePreMigrationSnapshot() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let rows = try releaseBeforeStepAdoptedDatabase(in: directory)
  let snapshotMark = try #require(
    try mark(of: StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: Fleet.start)))
  let liveMark: Int64
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(30)
    _ = try node.clockGuard.flush()
    liveMark = try #require(try node.storedMark()).highWater
    try node.database.withConnection { connection in
      try connection.run(
        "INSERT INTO clock_events (at, event, high_water, seconds) VALUES (?1, 'step_adopted', ?1, 0)",
        .integer(liveMark))
    }
  }
  let snapshot = try #require(try Snapshots.list(clockNodeKind, in: directory.path).first)

  _ = try Snapshots.restore(
    releaseBeforeStepAdopted, in: directory.path, snapshot: snapshot, at: system.unixSeconds)

  let back = try StateDatabase.open(releaseBeforeStepAdopted, in: directory.path, at: system.unixSeconds)
  #expect(try appliedClockMigrations(of: back) == [1, 2])
  let restored = try everyRow(of: back)
  #expect(Array(restored.prefix(rows.count - 1)) == rows.dropLast())
  #expect(
    restored.dropFirst(rows.count - 1) == [
      "41 470 'state_changed' 470 'unconfirmed' 'ok' 0 NULL NULL NULL 2",
      "42 \(system.unixSeconds) 'restored' \(liveMark) NULL NULL \(liveMark - snapshotMark) NULL NULL NULL NULL",
    ])
  #expect(try mark(of: back) == liveMark)
  try back.withConnection { connection in
    let log = try connection.row("SELECT sql FROM sqlite_schema WHERE name = 'clock_events'") {
      try $0.text(0)
    }
    #expect(log?.contains("step_adopted") == false)
  }
}
