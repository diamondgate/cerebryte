import CerebryteProtocol
import Foundation

/// The clock mark a ``ClockGuard`` keeps, in a node's state database with the `clock` component
/// (docs/spec/time.md, "The mark"): one row with the latest second the node's clock has shown, and the append-only
/// `clock_events` log beside it. The triggers guard against mistakes, not against a tamperer: the mark is lowered
/// only by a reset recorded in the same transaction, a quarantine starts and ends only with its event, and neither
/// table loses a row, to a delete or to a replace.
public struct ClockMarkStore: Sendable {
  public static let migrations = [
    Migration(
      component: "clock", version: 1,
      sql: """
        CREATE TABLE clock_mark (
          slot            INTEGER PRIMARY KEY CHECK (slot = 1),
          high_water      INTEGER NOT NULL,
          quarantined     INTEGER NOT NULL CHECK (quarantined IN (0, 1)),
          written_at_ms   INTEGER NOT NULL,
          boot_id         TEXT,
          boot_elapsed_ms INTEGER CHECK (boot_elapsed_ms >= 0),
          drift_ms        INTEGER NOT NULL DEFAULT 0 CHECK (drift_ms >= 0),
          CHECK ((boot_id IS NULL) = (boot_elapsed_ms IS NULL))
        ) STRICT;

        CREATE TABLE clock_events (
          sequence            INTEGER PRIMARY KEY CHECK (sequence > 0),
          at                  INTEGER NOT NULL,
          event               TEXT    NOT NULL CHECK (event IN ('started', 'state_changed', 'stepped_forward',
                                'start_unconfirmed', 'reset_applied', 'quarantine_completed', 'restored',
                                'step_vetoed', 'drift_detected')),
          high_water          INTEGER NOT NULL,
          from_state          TEXT    CHECK (from_state IN ('ok', 'holding', 'behind', 'unconfirmed', 'quarantined')),
          to_state            TEXT    CHECK (to_state IN ('ok', 'holding', 'behind', 'unconfirmed', 'quarantined')),
          seconds             INTEGER,
          replaced_high_water INTEGER,
          reset_object        BLOB,
          reset_hash          BLOB    CHECK (reset_hash IS NULL OR length(reset_hash) = 32),
          CHECK (event NOT IN ('started', 'state_changed', 'reset_applied', 'quarantine_completed')
            OR to_state IS NOT NULL),
          CHECK (event NOT IN ('state_changed', 'reset_applied', 'quarantine_completed') OR from_state IS NOT NULL),
          CHECK (event NOT IN ('started', 'stepped_forward', 'start_unconfirmed', 'restored', 'drift_detected')
            OR from_state IS NULL),
          CHECK (event NOT IN ('stepped_forward', 'start_unconfirmed', 'restored', 'drift_detected')
            OR (to_state IS NULL AND seconds IS NOT NULL)),
          CHECK ((event = 'reset_applied') = (reset_object IS NOT NULL)),
          CHECK ((reset_object IS NULL) = (reset_hash IS NULL)),
          CHECK ((reset_object IS NULL) = (replaced_high_water IS NULL))
        ) STRICT;

        -- A database with history starts from the latest time a migration was applied to it: a time this node's
        -- clock has shown.
        INSERT INTO clock_mark (slot, high_water, quarantined, written_at_ms)
        SELECT 1, max(applied_at), 0, max(applied_at) * 1000 FROM schema_migrations HAVING count(*) > 0;

        CREATE TRIGGER clock_events_no_update BEFORE UPDATE ON clock_events
        BEGIN SELECT RAISE(ABORT, 'clock_events is append-only'); END;

        CREATE TRIGGER clock_events_no_delete BEFORE DELETE ON clock_events
        BEGIN SELECT RAISE(ABORT, 'clock_events is append-only'); END;

        CREATE TRIGGER clock_mark_no_delete BEFORE DELETE ON clock_mark
        BEGIN SELECT RAISE(ABORT, 'the clock mark is never deleted'); END;

        CREATE TRIGGER clock_mark_lowered_only_by_a_reset BEFORE UPDATE OF high_water ON clock_mark
        WHEN NEW.high_water < OLD.high_water AND NOT EXISTS (
          SELECT 1 FROM clock_events
          WHERE sequence = (SELECT max(sequence) FROM clock_events) AND event = 'reset_applied'
            AND replaced_high_water = OLD.high_water AND high_water = NEW.high_water)
        BEGIN SELECT RAISE(ABORT, 'the clock mark is lowered only by a reset'); END;

        CREATE TRIGGER clock_mark_quarantined_only_by_its_events BEFORE UPDATE OF quarantined ON clock_mark
        WHEN NEW.quarantined <> OLD.quarantined AND NOT EXISTS (
          SELECT 1 FROM clock_events
          WHERE sequence = (SELECT max(sequence) FROM clock_events)
            AND CASE NEW.quarantined WHEN 1 THEN event IN ('reset_applied', 'restored')
              ELSE event = 'quarantine_completed' END)
        BEGIN SELECT RAISE(ABORT, 'a quarantine starts with a reset and ends with its completion'); END;

        CREATE TRIGGER clock_mark_no_replace BEFORE INSERT ON clock_mark
        WHEN EXISTS (SELECT 1 FROM clock_mark)
        BEGIN SELECT RAISE(ABORT, 'the clock mark is never deleted'); END;

        CREATE TRIGGER clock_events_no_replace BEFORE INSERT ON clock_events
        WHEN EXISTS (SELECT 1 FROM clock_events WHERE sequence = NEW.sequence)
        BEGIN SELECT RAISE(ABORT, 'clock_events is append-only'); END;
        """),
    // A spell of flaps between `unconfirmed` and one other state, each caused by a reading that ran out of tries, is
    // its first change in the event log and, when it ends, a summary of the rest, counting the spell's flaps into
    // `unconfirmed`; the spell's open part is the one row of `clock_spell` (docs/spec/time.md, "Spells"). The event
    // log's own triggers are as clock migration 1 made them.
    Migration(
      component: "clock", version: 2,
      sql: """
        ALTER TABLE clock_events ADD COLUMN exhausted_readings INTEGER
          CHECK (exhausted_readings IS NULL OR (event = 'state_changed' AND exhausted_readings > 0));

        CREATE TABLE clock_spell (
          slot               INTEGER PRIMARY KEY CHECK (slot = 1),
          first_sequence     INTEGER NOT NULL,
          began_from         TEXT    NOT NULL CHECK (began_from IN ('ok', 'holding', 'behind')),
          at                 INTEGER NOT NULL,
          high_water         INTEGER NOT NULL,
          from_state         TEXT    NOT NULL,
          to_state           TEXT    NOT NULL,
          seconds            INTEGER,
          changes            INTEGER NOT NULL CHECK (changes > 0),
          exhausted_readings INTEGER NOT NULL CHECK (exhausted_readings > 0),
          CHECK (from_state IS NOT to_state AND from_state IN (began_from, 'unconfirmed')
            AND to_state IN (began_from, 'unconfirmed'))
        ) STRICT;

        -- The spell's first row, the state it began from, and its time, mark and counts never go back.
        CREATE TRIGGER clock_spell_never_lowered BEFORE UPDATE ON clock_spell
        WHEN NEW.first_sequence IS NOT OLD.first_sequence OR NEW.began_from IS NOT OLD.began_from
          OR NEW.at < OLD.at OR NEW.high_water < OLD.high_water OR NEW.changes < OLD.changes
          OR NEW.exhausted_readings < OLD.exhausted_readings
        BEGIN SELECT RAISE(ABORT, 'the open clock spell never goes back'); END;

        CREATE TRIGGER clock_spell_no_replace BEFORE INSERT ON clock_spell
        WHEN EXISTS (SELECT 1 FROM clock_spell)
        BEGIN SELECT RAISE(ABORT, 'the open clock spell never goes back'); END;
        """),
    // SQLite cannot change a CHECK, so the event log is rebuilt with `step_adopted` among its kinds, every row kept
    // with its sequence. The two `clock_mark` triggers that read the log are dropped first and made again unchanged,
    // so renaming the old table cannot rewrite them, whatever `legacy_alter_table` is; the log's own triggers go with
    // the old table and are made again unchanged (docs/spec/time.md, "Event log").
    Migration(
      component: "clock", version: 3,
      sql: """
        DROP TRIGGER clock_mark_lowered_only_by_a_reset;
        DROP TRIGGER clock_mark_quarantined_only_by_its_events;

        ALTER TABLE clock_events RENAME TO clock_events_before_step_adopted;

        CREATE TABLE clock_events (
          sequence            INTEGER PRIMARY KEY CHECK (sequence > 0),
          at                  INTEGER NOT NULL,
          event               TEXT    NOT NULL CHECK (event IN ('started', 'state_changed', 'stepped_forward',
                                'start_unconfirmed', 'reset_applied', 'quarantine_completed', 'restored',
                                'step_vetoed', 'drift_detected', 'step_adopted')),
          high_water          INTEGER NOT NULL,
          from_state          TEXT    CHECK (from_state IN ('ok', 'holding', 'behind', 'unconfirmed', 'quarantined')),
          to_state            TEXT    CHECK (to_state IN ('ok', 'holding', 'behind', 'unconfirmed', 'quarantined')),
          seconds             INTEGER,
          replaced_high_water INTEGER,
          reset_object        BLOB,
          reset_hash          BLOB    CHECK (reset_hash IS NULL OR length(reset_hash) = 32),
          exhausted_readings  INTEGER
            CHECK (exhausted_readings IS NULL OR (event = 'state_changed' AND exhausted_readings > 0)),
          CHECK (event NOT IN ('started', 'state_changed', 'reset_applied', 'quarantine_completed')
            OR to_state IS NOT NULL),
          CHECK (event NOT IN ('state_changed', 'reset_applied', 'quarantine_completed') OR from_state IS NOT NULL),
          CHECK (event NOT IN ('started', 'stepped_forward', 'start_unconfirmed', 'restored', 'drift_detected')
            OR from_state IS NULL),
          CHECK (event NOT IN ('stepped_forward', 'start_unconfirmed', 'restored', 'drift_detected')
            OR (to_state IS NULL AND seconds IS NOT NULL)),
          CHECK ((event = 'reset_applied') = (reset_object IS NOT NULL)),
          CHECK ((reset_object IS NULL) = (reset_hash IS NULL)),
          CHECK ((reset_object IS NULL) = (replaced_high_water IS NULL)),
          CHECK (event <> 'step_adopted' OR (from_state IS NULL AND to_state IS NULL AND seconds IS NOT NULL))
        ) STRICT;

        INSERT INTO clock_events (sequence, at, event, high_water, from_state, to_state, seconds, replaced_high_water,
          reset_object, reset_hash, exhausted_readings)
        SELECT sequence, at, event, high_water, from_state, to_state, seconds, replaced_high_water, reset_object,
          reset_hash, exhausted_readings
        FROM clock_events_before_step_adopted ORDER BY sequence;

        DROP TABLE clock_events_before_step_adopted;

        CREATE TRIGGER clock_events_no_update BEFORE UPDATE ON clock_events
        BEGIN SELECT RAISE(ABORT, 'clock_events is append-only'); END;

        CREATE TRIGGER clock_events_no_delete BEFORE DELETE ON clock_events
        BEGIN SELECT RAISE(ABORT, 'clock_events is append-only'); END;

        CREATE TRIGGER clock_mark_lowered_only_by_a_reset BEFORE UPDATE OF high_water ON clock_mark
        WHEN NEW.high_water < OLD.high_water AND NOT EXISTS (
          SELECT 1 FROM clock_events
          WHERE sequence = (SELECT max(sequence) FROM clock_events) AND event = 'reset_applied'
            AND replaced_high_water = OLD.high_water AND high_water = NEW.high_water)
        BEGIN SELECT RAISE(ABORT, 'the clock mark is lowered only by a reset'); END;

        CREATE TRIGGER clock_mark_quarantined_only_by_its_events BEFORE UPDATE OF quarantined ON clock_mark
        WHEN NEW.quarantined <> OLD.quarantined AND NOT EXISTS (
          SELECT 1 FROM clock_events
          WHERE sequence = (SELECT max(sequence) FROM clock_events)
            AND CASE NEW.quarantined WHEN 1 THEN event IN ('reset_applied', 'restored')
              ELSE event = 'quarantine_completed' END)
        BEGIN SELECT RAISE(ABORT, 'a quarantine starts with a reset and ends with its completion'); END;

        CREATE TRIGGER clock_events_no_replace BEFORE INSERT ON clock_events
        WHEN EXISTS (SELECT 1 FROM clock_events WHERE sequence = NEW.sequence)
        BEGIN SELECT RAISE(ABORT, 'clock_events is append-only'); END;
        """),
  ]

  private let database: Database

  public init(database: Database) { self.database = database }

  /// The latest reset applied, nil before any.
  func latestAppliedReset() throws -> LatestReset? {
    try database.withConnection { connection in
      try connection.row(
        """
        SELECT reset_hash, replaced_high_water, high_water, at FROM clock_events WHERE reset_hash IS NOT NULL
        ORDER BY sequence DESC LIMIT 1
        """
      ) { row in
        LatestReset(
          hash: try row.blob(0), lowered: difference(try row.integer(1), try row.integer(2)),
          appliedAt: try row.integer(3))
      }
    }
  }

  /// The stored mark; nil before the first write.
  func load() throws -> StoredMark? {
    try database.withConnection { try Self.load(in: $0) }
  }

  private static func load(in connection: Connection) throws -> StoredMark? {
    try connection.row(
      """
      SELECT high_water, quarantined, written_at_ms, boot_id, boot_elapsed_ms, drift_ms FROM clock_mark
      WHERE slot = 1
      """
    ) { row in
      let boot = try row.optionalText(3).flatMap { id in
        try row.optionalInteger(4).map { BootReading(bootID: id, elapsed: .milliseconds($0)) }
      }
      return StoredMark(
        highWater: try row.integer(0), quarantined: try row.integer(1) == 1,
        writtenAt: MarkReading(
          systemMilliseconds: try row.integer(2), boot: boot, driftMilliseconds: try row.integer(5)))
    }
  }

  /// Records `events` and raises the mark to `highWater`, never lowering it, in one transaction.
  func record(_ events: [ClockEvent], raisingMarkTo highWater: Int64, at reading: MarkReading) throws {
    try database.withConnection { connection in
      try connection.transaction {
        try Self.raise(to: highWater, at: reading, in: connection)
        try Self.insert(events, in: connection)
      }
    }
  }

  /// Records `events`, then the reset, and lowers the mark to the reset's new high water with a quarantine pending,
  /// in one transaction. The mark is raised to `reset.replacedHighWater` first, since the latest write may lag it.
  /// Throws ``ResetAlreadyApplied``, changing nothing, when a reset with the same hash is already recorded.
  func applyReset(_ reset: AppliedReset, after events: [ClockEvent], at reading: MarkReading) throws {
    try database.withConnection { connection in
      try connection.transaction {
        let applied = try connection.row(
          "SELECT 1 FROM clock_events WHERE reset_hash = ?1", [.blob(reset.hash)]
        ) { _ in true }
        guard applied == nil else { throw ResetAlreadyApplied() }
        try Self.raise(to: reset.replacedHighWater, at: reading, in: connection)
        try Self.insert(events, in: connection)
        try Self.append(reset.event, object: reset.object, hash: reset.hash, in: connection)
        try connection.run(
          "UPDATE clock_mark SET high_water = ?1, quarantined = 1 WHERE slot = 1",
          .integer(reset.event.highWater))
      }
    }
  }

  /// Records `events`, the last of them the quarantine's completion, and ends the quarantine, in one transaction.
  func completeQuarantine(_ events: [ClockEvent], raisingMarkTo highWater: Int64, at reading: MarkReading)
    throws
  {
    try database.withConnection { connection in
      try connection.transaction {
        try Self.raise(to: highWater, at: reading, in: connection)
        try Self.insert(events, in: connection)
        try connection.run("UPDATE clock_mark SET quarantined = 0 WHERE slot = 1")
      }
    }
  }

  /// Raises the stored mark to `highWater`, never lowering it, or stores the first mark, with the clocks read
  /// at the write. An update and then an insert, not an upsert: an upsert is an insert first, which the replace
  /// guard refuses once a mark is stored.
  private static func raise(to highWater: Int64, at reading: MarkReading, in connection: Connection) throws {
    let boot = reading.boot.map { SQLiteValue.text($0.bootID) } ?? .null
    let elapsed = reading.boot.map { SQLiteValue.integer(milliseconds($0.elapsed)) } ?? .null
    try connection.run(
      """
      UPDATE clock_mark SET high_water = max(high_water, ?1), written_at_ms = ?2, boot_id = ?3, boot_elapsed_ms = ?4,
        drift_ms = ?5
      WHERE slot = 1
      """, .integer(highWater), .integer(reading.systemMilliseconds), boot, elapsed,
      .integer(reading.driftMilliseconds))
    guard connection.changes == 0 else { return }
    try connection.run(
      """
      INSERT INTO clock_mark (slot, high_water, quarantined, written_at_ms, boot_id, boot_elapsed_ms, drift_ms)
      VALUES (1, ?1, 0, ?2, ?3, ?4, ?5)
      """, .integer(highWater), .integer(reading.systemMilliseconds), boot, elapsed,
      .integer(reading.driftMilliseconds))
  }

  /// The mark of the database a restore replaces and the resets applied to it, read before the snapshot is copied
  /// over it; nil when it has no mark.
  static func carriable(from connection: Connection) throws -> CarriableClock? {
    guard try hasClockTables(connection), let mark = try load(in: connection) else { return nil }
    let resets = try connection.rows(
      """
      SELECT at, high_water, from_state, to_state, replaced_high_water, reset_object, reset_hash FROM clock_events
      WHERE event = 'reset_applied' ORDER BY sequence
      """
    ) { row in
      [
        SQLiteValue.integer(try row.integer(0)), .integer(try row.integer(1)), .text(try row.text(2)),
        .text(try row.text(3)), .integer(try row.integer(4)), .blob(try row.blob(5)), .blob(try row.blob(6)),
      ]
    }
    return CarriableClock(mark: mark, resets: resets)
  }

  /// Carries `live`'s mark and resets into the restored database, inside the restore's transaction, so a restore
  /// never lowers the mark, drops a pending quarantine or forgets a reset: each reset applied that the restored
  /// database does not hold is recorded again as it was, its exact bytes and hash with it, so it still applies only
  /// once and the log still shows who signed it. The restored mark is the greater of the two, quarantined if either
  /// is, and a `restored` event records how far the carry raised it. It is written with the live node's last
  /// reading, its boot clock with it, whichever mark is the greater: the live node's writes are the only readings
  /// of this boot, so a start within it counts a set back from the live node's count, or, behind a snapshot's
  /// greater mark, from its last write. The snapshot's own reading is never carried, so the restored node's next
  /// start cannot take the time since that write as passed.
  static func carry(_ carried: CarriableClock, into connection: Connection, at now: Int64) throws {
    guard try hasClockTables(connection) else { throw StorageError.restoreWouldDropClockMark }
    // The restored database's own open spell ends at the restore; a snapshot from before clock migration 2 has none.
    if try hasSpellTable(connection), let spell = try openSpell(in: connection) {
      try close(spell, in: connection)
    }
    for reset in carried.resets {
      try connection.run(
        """
        INSERT INTO clock_events (at, event, high_water, from_state, to_state, replaced_high_water, reset_object,
          reset_hash)
        SELECT ?1, 'reset_applied', ?2, ?3, ?4, ?5, ?6, ?7
        WHERE NOT EXISTS (SELECT 1 FROM clock_events WHERE reset_hash = ?7)
        """, reset)
    }
    let live = carried.mark
    let restored = try load(in: connection)
    let highWater = max(live.highWater, restored?.highWater ?? live.highWater)
    try insert(
      ClockEvent(
        kind: .restored, at: now, highWater: highWater, from: nil, to: nil,
        seconds: difference(highWater, restored?.highWater ?? highWater), replacedHighWater: nil),
      object: nil, hash: nil, in: connection)
    let drift = max(live.writtenAt.driftMilliseconds, restored?.writtenAt.driftMilliseconds ?? 0)
    let written = MarkReading(
      systemMilliseconds: live.writtenAt.systemMilliseconds, boot: live.writtenAt.boot,
      driftMilliseconds: drift)
    try raise(to: highWater, at: written, in: connection)
    if live.quarantined {
      try connection.run("UPDATE clock_mark SET quarantined = 1 WHERE slot = 1")
    }
  }

  private static func hasSpellTable(_ connection: Connection) throws -> Bool {
    try connection.row("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'clock_spell'") { _ in
      true
    }
      ?? false
  }

  private static func hasClockTables(_ connection: Connection) throws -> Bool {
    try connection.row("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'clock_mark'") { _ in true
    }
      ?? false
  }

  private static func insert(_ events: [ClockEvent], in connection: Connection) throws {
    for event in events { try append(event, object: nil, hash: nil, in: connection) }
  }

  /// Appends `event` as the event log keeps a spell of flaps (docs/spec/time.md, "Spells"). A change that continues
  /// the open spell updates the spell's row instead; any other event closes the spell first, its summary appended
  /// before the event; and a change into `unconfirmed` that a reading that ran out of tries caused opens a spell.
  private static func append(_ event: ClockEvent, object: Data?, hash: Data?, in connection: Connection)
    throws
  {
    if let spell = try openSpell(in: connection) {
      guard !spell.continues(with: event) else { return try extend(with: event, in: connection) }
      try close(spell, in: connection)
    }
    if OpenSpell.begins(with: event), let from = event.from {
      try open(event, from: from, in: connection)
    } else {
      try insert(event, object: object, hash: hash, in: connection)
    }
  }

  private static func openSpell(in connection: Connection) throws -> OpenSpell? {
    try connection.row(
      """
      SELECT began_from, at, high_water, from_state, to_state, seconds, changes, exhausted_readings FROM clock_spell
      WHERE slot = 1
      """
    ) { row in
      OpenSpell(
        beganFrom: try state(row.text(0)), at: try row.integer(1), highWater: try row.integer(2),
        from: try state(row.text(3)), to: try state(row.text(4)), seconds: try row.optionalInteger(5),
        changes: try row.integer(6), exhaustedReadings: try row.integer(7))
    }
  }

  private static func state(_ text: String) throws -> ClockState {
    guard let state = ClockState(rawValue: text) else {
      throw SQLiteError.misuse("unknown clock state \(text)")
    }
    return state
  }

  /// Appends the spell's first change, counting one reading that ran out of tries, and opens the spell with it.
  private static func open(_ event: ClockEvent, from: ClockState, in connection: Connection) throws {
    try connection.run(
      """
      INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings)
      VALUES (?1, 'state_changed', ?2, ?3, 'unconfirmed', ?4, 1)
      """, .integer(event.at), .integer(event.highWater), .text(from.rawValue),
      optional(event.seconds, SQLiteValue.integer))
    try connection.run(
      """
      INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, seconds,
        changes, exhausted_readings)
      VALUES (1, last_insert_rowid(), ?1, ?2, ?3, ?1, 'unconfirmed', ?4, 1, 1)
      """, .text(from.rawValue), .integer(event.at), .integer(event.highWater),
      optional(event.seconds, SQLiteValue.integer))
  }

  /// Takes `event` as the spell's latest change; a change into `unconfirmed` counts one more reading that ran out of
  /// tries.
  private static func extend(with event: ClockEvent, in connection: Connection) throws {
    try connection.run(
      """
      UPDATE clock_spell
      SET at = ?1, high_water = ?2, from_state = ?3, to_state = ?4, seconds = ?5, changes = changes + 1,
        exhausted_readings = exhausted_readings + ?6
      WHERE slot = 1
      """, .integer(event.at), .integer(event.highWater), optional(event.from?.rawValue, SQLiteValue.text),
      optional(event.to?.rawValue, SQLiteValue.text), optional(event.seconds, SQLiteValue.integer),
      .integer(event.to == .unconfirmed ? 1 : 0))
  }

  /// Appends the spell's summary, its latest change with its count, unless its first change is all it holds, and
  /// clears it: in the caller's transaction, so the count is never lost or written twice.
  private static func close(_ spell: OpenSpell, in connection: Connection) throws {
    if spell.changes > 1 {
      try connection.run(
        """
        INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, exhausted_readings)
        VALUES (?1, 'state_changed', ?2, ?3, ?4, ?5, ?6)
        """, .integer(spell.at), .integer(spell.highWater), .text(spell.from.rawValue),
        .text(spell.to.rawValue), optional(spell.seconds, SQLiteValue.integer),
        .integer(spell.exhaustedReadings))
    }
    try connection.execute("DELETE FROM clock_spell")
  }

  /// Names no column clock migration 2 added: a restore writes its events with it into a snapshot from before it.
  private static func insert(
    _ event: ClockEvent, object: Data?, hash: Data?, in connection: Connection
  ) throws {
    try connection.run(
      """
      INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds, replaced_high_water,
        reset_object, reset_hash)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
      """, .integer(event.at), .text(event.kind.rawValue), .integer(event.highWater),
      optional(event.from?.rawValue, SQLiteValue.text), optional(event.to?.rawValue, SQLiteValue.text),
      optional(event.seconds, SQLiteValue.integer), optional(event.replacedHighWater, SQLiteValue.integer),
      optional(object, SQLiteValue.blob), optional(hash, SQLiteValue.blob))
  }

  private static func optional<T>(_ value: T?, _ wrap: (T) -> SQLiteValue) -> SQLiteValue {
    value.map(wrap) ?? .null
  }
}

/// A reset whose hash is already in the event log.
struct ResetAlreadyApplied: Error {}

/// The open part of a spell of flaps, as `clock_spell` holds it: the state the spell began from, its latest change,
/// how many changes it holds, its first included, and how many readings that ran out of tries made it `unconfirmed`.
struct OpenSpell: Equatable {
  let beganFrom: ClockState
  let at: Int64
  let highWater: Int64
  let from: ClockState
  let to: ClockState
  let seconds: Int64?
  let changes: Int64
  let exhaustedReadings: Int64

  /// Whether `event` begins a spell: a change into `unconfirmed`, from a state a spell begins from, that a reading
  /// that ran out of tries caused.
  static func begins(with event: ClockEvent) -> Bool {
    event.kind == .stateChanged && event.byExhaustedReading && event.to == .unconfirmed
      && event.from.map { [.ok, .holding, .behind].contains($0) } ?? false
  }

  /// Whether `event` continues the spell: a change a reading that ran out of tries caused, or the next within the
  /// spread limit ended, from the state the spell is in to the other of its two, no earlier and with a mark no lower.
  func continues(with event: ClockEvent) -> Bool {
    guard event.kind == .stateChanged, event.byExhaustedReading, let from = event.from, let to = event.to
    else {
      return false
    }
    return from == self.to && to != from && [beganFrom, .unconfirmed].contains(to) && event.at >= at
      && event.highWater >= highWater
  }
}

/// What a restore carries of the clock from the database it replaces: its mark, and the columns of each
/// `reset_applied` event, oldest first.
struct CarriableClock {
  let mark: StoredMark
  let resets: [[SQLiteValue]]
}

/// The mark as stored.
struct StoredMark: Equatable {
  let highWater: Int64
  let quarantined: Bool
  /// The clocks read when it was last written.
  let writtenAt: MarkReading
}

/// What is written beside the mark: the system clock and the boot clock, read together, and how far the mark has
/// crept ahead of the monotonic clock.
struct MarkReading: Equatable, Sendable {
  let systemMilliseconds: Int64
  let boot: BootReading?
  /// The drift bucket's level, rounded up.
  let driftMilliseconds: Int64

  init(systemMilliseconds: Int64, boot: BootReading?, driftMilliseconds: Int64) {
    self.systemMilliseconds = systemMilliseconds
    self.boot = boot
    self.driftMilliseconds = driftMilliseconds
  }

  init(system: TimeInterval, boot: BootReading?, drift: TimeInterval) {
    self.init(
      systemMilliseconds: wholeSeconds(Date(timeIntervalSince1970: system * 1000)), boot: boot,
      driftMilliseconds: Int64(exactly: (drift * 1000).rounded(.up)) ?? .max)
  }
}

/// Whole milliseconds of `duration`, saturating.
func milliseconds(_ duration: Duration) -> Int64 {
  let (seconds, attoseconds) = duration.components
  let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1000)
  guard !overflow else { return seconds < 0 ? .min : .max }
  return whole.addingReportingOverflow(attoseconds / 1_000_000_000_000_000).partialValue
}

/// A reset as the store records it: its event, the mark it replaces, and the object's exact bytes and content hash.
/// The latest reset applied to a node's mark.
public struct LatestReset: Equatable, Sendable {
  /// Its content hash.
  public let hash: Data
  /// How far it lowered the mark: the mark it replaced less the one it set.
  public let lowered: Int64
  /// When it was applied: the time of its `reset_applied` event, which a restore carries.
  public let appliedAt: Int64

  public init(hash: Data, lowered: Int64, appliedAt: Int64) {
    self.hash = hash
    self.lowered = lowered
    self.appliedAt = appliedAt
  }
}

struct AppliedReset {
  let event: ClockEvent
  let replacedHighWater: Int64
  let object: Data
  let hash: Data
}
