import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

@Test(.timeLimit(.minutes(1))) func theClockMigrationIsAsShipped() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start)
  let checksum = try database.withConnection { connection in
    try connection.row("SELECT lower(hex(checksum)) FROM schema_migrations WHERE component = 'clock'") {
      try $0.text(0)
    }
  }
  #expect(checksum == "c281e0973945c4c132ad095dc45e23220278443ce19998a150b526ae2e263757")
}

/// A database from before the clock component gains its tables after a snapshot, with its other state untouched,
/// and a mark seeded from the latest time a migration was applied to it, a time this node's clock has shown;
/// opening it again applies nothing more.
@Test(.timeLimit(.minutes(1))) func theClockMigrationAppliesToADatabaseWithoutItAfterASnapshot() throws {
  let directory = try TemporaryDirectory()
  let earlier = DatabaseKind(
    name: clockNodeKind.name, applicationID: clockNodeKind.applicationID,
    migrations: SQLiteReplayStore.migrations)
  let key = ReplayKey(signer: .rosterKey(Fleet.mac), uniqueID: SignedObjectHeader.newUniqueID())
  let at = { (seconds: Int64) in Date(timeIntervalSince1970: TimeInterval(seconds)) }
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    #expect(
      try SQLiteReplayStore(database: database).insert(
        key, retainUntil: at(Fleet.start + 600), at: at(Fleet.start)))
  }
  let system = ManualClock(Fleet.start + 10)
  do {
    let node = try GuardedNode(in: directory, system: system)
    #expect(
      try Snapshots.list(clockNodeKind, in: directory.path) == ["node-001800000010-pre-migration.sqlite"])
    #expect(try SQLiteReplayStore(database: node.database).contains(key, at: at(Fleet.start + 10)))
    #expect(try node.storedMark() == StoredMarkRow(highWater: Fleet.start, quarantined: false))
    // Nothing says how much of the gap since then passed while the node was stopped.
    #expect(node.state == .unconfirmed)
    #expect(node.now == Fleet.start)
    let events = try node.clockGuard.flush()
    #expect(events.map(\.kind) == [.started, .startUnconfirmed])
    #expect(events.map(\.seconds) == [10, 10])
  }
  let reopened = try StateDatabase.open(clockNodeKind, in: directory.path, at: Fleet.start + 20)
  #expect(try reopened.withConnection { try Migrator.pending(clockNodeKind.migrations, in: $0) }.isEmpty)
  #expect(try Snapshots.list(clockNodeKind, in: directory.path).count == 1)
}

@Test(.timeLimit(.minutes(1))) func anInterruptedClockMigrationLeavesNoTraceAndRunsAgain() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply(SQLiteReplayStore.migrations, to: connection, at: Fleet.start)
  // Something in the way part-way through: the migration fails after its first statement.
  try connection.execute("CREATE TABLE clock_events (x INTEGER)")
  #expect(throws: (any Error).self) {
    try Migrator.apply(ClockMarkStore.migrations, to: connection, at: Fleet.start)
  }
  #expect(
    try Migrator.pending(clockNodeKind.migrations, in: connection).map { "\($0.component) \($0.version)" }
      == ["clock 1", "clock 2", "clock 3"])
  #expect(
    try connection.row("SELECT count(*) FROM sqlite_schema WHERE name = 'clock_mark'") { try $0.integer(0) }
      == 0)
  try connection.execute("DROP TABLE clock_events")
  try Migrator.apply(
    try Migrator.pending(clockNodeKind.migrations, in: connection), to: connection, at: Fleet.start)
  #expect(try Migrator.pending(clockNodeKind.migrations, in: connection).isEmpty)
}

/// The triggers guard against mistakes, not against a tamperer: the mark is lowered only with a reset recorded
/// just before, a quarantine starts and ends only with its event, and neither table loses a row.
@Test(.timeLimit(.minutes(1))) func theMarkIsLoweredOnlyByAResetAndTheEventLogIsAppendOnly() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  _ = try node.clockGuard.flush()
  let refused: [StaticString] = [
    "UPDATE clock_mark SET high_water = high_water - 1",
    "UPDATE clock_mark SET quarantined = 1",
    "DELETE FROM clock_mark",
    "UPDATE clock_events SET at = 0",
    "DELETE FROM clock_events",
  ]
  for sql in refused {
    #expect(throws: (any Error).self) { try node.database.withConnection { try $0.execute(sql) } }
  }
  try node.database.withConnection { try $0.execute("UPDATE clock_mark SET high_water = high_water + 1") }
  #expect(try node.storedMark() == StoredMarkRow(highWater: Fleet.start + 1, quarantined: false))
  #expect(try node.events() == ["started ok"])
}

/// Every clock table refuses a replace on every key, read from the schema and tried on stored rows: a spell is open,
/// so its table holds a row to try.
@Test(.timeLimit(.minutes(1))) func everyAppendOnlyClockTableRefusesAReplace() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(1)
  node.exhaustedReading()
  _ = try node.clockGuard.flush()
  try node.database.withConnection { connection throws in
    #expect(try appendOnlyTables(in: connection) == ["clock_events", "clock_mark"])
    #expect(try checkReplaceGuards(in: connection) == .passed)
  }
}

/// A replace of the mark's row would lower the mark and clear a pending quarantine with no reset recorded.
@Test(.timeLimit(.minutes(1))) func aReplaceCannotLowerTheMarkOrClearAQuarantine() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  try corrected.apply(try corrected.reset())
  let before = try corrected.node.storedMark()
  #expect(before?.quarantined == true)
  #expect(throws: (any Error).self) {
    try corrected.node.database.withConnection { connection in
      try connection.execute(
        "INSERT OR REPLACE INTO clock_mark (slot, high_water, quarantined, written_at_ms) VALUES (1, 0, 0, 0)"
      )
    }
  }
  #expect(try corrected.node.storedMark() == before)
}

/// A write never lowers the stored mark, whatever mark it is given.
@Test(.timeLimit(.minutes(1))) func aWriteBelowTheStoredMarkLeavesItAsItIs() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(100)
  _ = try node.clockGuard.flush()
  try ClockMarkStore(database: node.database).record(
    [], raisingMarkTo: Fleet.start + 50,
    at: MarkReading(system: TimeInterval(Fleet.start + 50), boot: nil, drift: 0))
  #expect(try node.storedMark()?.highWater == Fleet.start + 100)
}

/// The event log takes the kinds docs/spec/time.md lists, those reserved for later included, and no other.
@Test(.timeLimit(.minutes(1))) func theClockEventLogTakesExactlyItsDocumentedKinds() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply(ClockMarkStore.migrations, to: connection, at: Fleet.start)
  let kinds: [(StaticString, Bool)] = [
    ("INSERT INTO clock_events (at, event, high_water, to_state) VALUES (0, 'started', 0, 'ok')", true),
    (
      "INSERT INTO clock_events (at, event, high_water, from_state, to_state, seconds) VALUES (0, 'state_changed', 0, 'ok', 'holding', 1)",
      true
    ),
    ("INSERT INTO clock_events (at, event, high_water, seconds) VALUES (0, 'stepped_forward', 0, 9)", true),
    ("INSERT INTO clock_events (at, event, high_water, seconds) VALUES (0, 'start_unconfirmed', 0, 9)", true),
    (
      "INSERT INTO clock_events (at, event, high_water, from_state, to_state) VALUES (0, 'quarantine_completed', 0, 'quarantined', 'ok')",
      true
    ),
    ("INSERT INTO clock_events (at, event, high_water, seconds) VALUES (0, 'restored', 0, 0)", true),
    ("INSERT INTO clock_events (at, event, high_water) VALUES (0, 'step_vetoed', 0)", true),
    ("INSERT INTO clock_events (at, event, high_water, seconds) VALUES (0, 'drift_detected', 0, 5)", true),
    ("INSERT INTO clock_events (at, event, high_water) VALUES (0, 'drift_detected', 0)", false),
    ("INSERT INTO clock_events (at, event, high_water, seconds) VALUES (0, 'step_adopted', 0, 1000)", true),
    ("INSERT INTO clock_events (at, event, high_water) VALUES (0, 'step_adopted', 0)", false),
    ("INSERT INTO clock_events (at, event, high_water) VALUES (0, 'clock_moved', 0)", false),
    ("INSERT INTO clock_events (at, event, high_water) VALUES (0, 'started', 0)", false),
    ("INSERT INTO clock_events (at, event, high_water, to_state) VALUES (0, 'restored', 0, 'ok')", false),
  ]
  for (sql, accepted) in kinds {
    if accepted {
      try connection.execute(sql)
    } else {
      #expect(throws: (any Error).self) { try connection.execute(sql) }
    }
  }
}

// MARK: - Restore

/// The clock node's database one release on: a migration of another component after the clock's, so opening it
/// snapshots a database that has a mark.
private let laterClockNodeKind = DatabaseKind(
  name: clockNodeKind.name, applicationID: clockNodeKind.applicationID,
  migrations: clockNodeKind.migrations + [TestKinds.v1])

/// A restore never takes the mark back: the restored database keeps the greater of its mark and the snapshot's,
/// and records the carry.
@Test(.timeLimit(.minutes(1))) func aRestoreNeverLowersTheMark() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(10)
    _ = try node.clockGuard.flush()
  }
  do {
    let node = try GuardedNode(in: directory, system: system, kind: laterClockNodeKind)
    node.pass(1000)
    _ = try node.clockGuard.flush()
  }
  _ = try Snapshots.restore(laterClockNodeKind, in: directory.path, snapshot: nil, at: system.unixSeconds)
  let restored = try GuardedNode(in: directory, system: system, kind: laterClockNodeKind)
  #expect(try restored.storedMark() == StoredMarkRow(highWater: Fleet.start + 1010, quarantined: false))
  let carried = try restored.database.withConnection { connection in
    try connection.row("SELECT high_water, seconds FROM clock_events WHERE event = 'restored'") {
      (try $0.integer(0), try $0.integer(1))
    }
  }
  #expect(carried?.0 == Fleet.start + 1010)
  #expect(carried?.1 == 1000)
  #expect(restored.now == Fleet.start + 1010)
}

/// A quarantine pending in the database a restore replaces is pending in the restored one.
@Test(.timeLimit(.minutes(1))) func aRestoreNeverDropsAPendingQuarantine() throws {
  let directory = try TemporaryDirectory()
  let system: ManualClock
  do {
    let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
    _ = try node.clockGuard.flush()
  }
  do {
    let corrected = try CorrectedNode(in: directory, kind: laterClockNodeKind)
    try corrected.apply(try corrected.reset())
    system = corrected.node.system
  }
  _ = try Snapshots.restore(laterClockNodeKind, in: directory.path, snapshot: nil, at: system.unixSeconds)
  let restored = try GuardedNode(in: directory, system: system, kind: laterClockNodeKind)
  #expect(try restored.storedMark()?.quarantined == true)
  #expect(restored.state == .quarantined)
}

/// A reset applied since the snapshot is carried into the restored database, its exact bytes and hash with it: the
/// log still shows who authorized it, and it is still applied only once.
@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheResetsAppliedSinceTheSnapshot() throws {
  let directory = try TemporaryDirectory()
  do {
    let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
    _ = try node.clockGuard.flush()
  }
  let system: ManualClock
  let mark: Int64
  let reset: ClockReset
  do {
    let corrected = try CorrectedNode(in: directory, kind: laterClockNodeKind)
    reset = try corrected.reset()
    try corrected.apply(reset)
    try corrected.node.clockGuard.completeQuarantine()
    (system, mark) = (corrected.node.system, corrected.mark)
  }
  _ = try Snapshots.restore(laterClockNodeKind, in: directory.path, snapshot: nil, at: system.unixSeconds)
  let restored = try GuardedNode(in: directory, system: system, kind: laterClockNodeKind)
  let kept = try restored.database.withConnection { connection in
    try connection.rows(
      "SELECT replaced_high_water, reset_object, reset_hash FROM clock_events WHERE event = 'reset_applied'"
    ) { (try $0.integer(0), try $0.blob(1), try $0.blob(2)) }
  }
  #expect(kept.map(\.0) == [mark])
  #expect(kept.map(\.1) == [reset.object.encoded])
  #expect(kept.map(\.2) == [reset.object.contentHash])
  #expect(restored.clockGuard.appliedReset == reset.object.contentHash)
  #expect(restored.clockGuard.latestReset?.appliedAt == mark - 3_600)
  // Behind the same mark again, with a clock that agrees with the reset: it is not applied twice.
  restored.step(3_480)
  restored.pass(120)
  #expect(restored.now == mark)
  restored.step(-3_600)
  #expect(restored.state == .behind)
  #expect(throws: ClockResetRefusal.alreadyApplied) {
    try restored.clockGuard.applyReset(reset, nodeID: Fleet.mac, agreementLimit: .seconds(5))
  }
}

/// A snapshot from before the clock component cannot replace a database that holds a mark, which would lose it;
/// the database is left as it was.
@Test(.timeLimit(.minutes(1))) func aRestoreThatWouldDropTheMarkIsRefused() throws {
  let directory = try TemporaryDirectory()
  let earlier = DatabaseKind(
    name: clockNodeKind.name, applicationID: clockNodeKind.applicationID,
    migrations: SQLiteReplayStore.migrations)
  let system = ManualClock(Fleet.start)
  do { _ = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start) }
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(100)
    _ = try node.clockGuard.flush()
  }
  #expect(throws: StorageError.restoreWouldDropClockMark) {
    try Snapshots.restore(
      clockNodeKind, in: directory.path, snapshot: "node-001800000000-pre-migration.sqlite",
      at: system.unixSeconds)
  }
  let node = try GuardedNode(in: directory, system: system)
  #expect(try node.storedMark()?.highWater == Fleet.start + 100)
}

/// A restore keeps the count of a node behind its mark: the mark it carries is written with the clocks read when the
/// node fell behind, so a start within the boot still sees a clock set back since then (docs/spec/time.md, "Reset").
@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheCountOfANodeBehindItsMark() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), boot: boot)
    _ = try node.clockGuard.flush()
  }
  let system: ManualClock
  let withheld: ClockReset
  do {
    let corrected = try CorrectedNode(in: directory, boot: boot, kind: laterClockNodeKind)
    withheld = try corrected.reset(issuedAt: corrected.raw)
    corrected.node.pass(1_000)
    corrected.node.step(-990)
    _ = try corrected.node.clockGuard.flush()
    system = corrected.node.system
  }
  _ = try Snapshots.restore(laterClockNodeKind, in: directory.path, snapshot: nil, at: system.unixSeconds)
  let restored = try GuardedNode(in: directory, system: system, boot: boot, kind: laterClockNodeKind)
  #expect(restored.state == .behind)
  #expect(throws: ClockResetRefusal.clockSetBack) {
    try restored.clockGuard.applyReset(withheld, nodeID: Fleet.mac, agreementLimit: .seconds(5))
  }
}

/// A snapshot taken before a reset brings its mark back, and the restored node is behind it: its mark is written
/// with the live node's last reading, so a start within the boot counts a set back from then. A second reset of that
/// mark, signed after the first and withheld, is refused once the clock is set back while the node is stopped. The
/// first is `already_applied`, so the node takes no work until a new reset of that mark is signed.
@Test(.timeLimit(.minutes(1))) func aRestoreOfASnapshotTakenBeforeAResetKeepsTheCount() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  let fleet = try Fleet()
  do {
    let node = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
    node.pass(100)
    _ = try node.clockGuard.flush()
  }
  let mark = Fleet.start + 100
  let verifier = ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: fleet.clock)
  let reset = { (issuedAt: Int64) in
    ClockReset(
      try verifier.verify(
        try fleet.clockReset(for: Fleet.mac, replaces: mark, issuedAt: issuedAt), current: fleet.roster,
        highestEpochSeen: 1))
  }
  let first: ClockReset
  let withheld: ClockReset
  let raw: Int64
  do {
    let node = try GuardedNode(in: directory, system: fleet.clock, boot: boot, kind: laterClockNodeKind)
    node.step(-3_600)
    #expect(node.state == .behind)
    raw = node.system.unixSeconds
    first = try reset(raw)
    withheld = try reset(raw + 1)
    try node.clockGuard.applyReset(first, nodeID: Fleet.mac, agreementLimit: .seconds(5))
    try node.clockGuard.completeQuarantine()
    node.pass(200)
    _ = try node.clockGuard.flush()
  }
  // Stopped for 50 s before the restore: time that passed, no set back.
  fleet.clock.advance(by: 50)
  boot.advance(by: .seconds(50))
  _ = try Snapshots.restore(
    laterClockNodeKind, in: directory.path, snapshot: nil, at: fleet.clock.unixSeconds)
  do {
    let restored = try GuardedNode(in: directory, system: fleet.clock, boot: boot, kind: laterClockNodeKind)
    #expect(restored.clockGuard.status.highWater == mark)
    #expect(restored.state == .behind)
    #expect(throws: ClockResetRefusal.alreadyApplied) {
      try restored.clockGuard.applyReset(first, nodeID: Fleet.mac, agreementLimit: .seconds(5))
    }
  }
  // Set back, while the restored node is stopped, to agree with the withheld reset.
  fleet.clock.advance(by: -249)
  let restored = try GuardedNode(in: directory, system: fleet.clock, boot: boot, kind: laterClockNodeKind)
  #expect(restored.state == .behind)
  #expect(throws: ClockResetRefusal.clockSetBack) {
    try restored.clockGuard.applyReset(withheld, nodeID: Fleet.mac, agreementLimit: .seconds(5))
  }
}
