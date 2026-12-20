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
  #expect(checksum == "b5cc1d79d107bdaae814cd12920e116aede5cf681aa3c31d0c297d5deea2308c")
}

/// A database from before the clock component gains its tables after a snapshot, with its other state untouched,
/// and its guard starts with no mark; opening it again applies nothing more.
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
    #expect(try node.storedMark() == nil)
    let started = try #require(try node.clockGuard.flush().first)
    #expect(started.kind == .started)
    #expect(started.seconds == nil)
    #expect(node.state == .ok)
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
  #expect(try Migrator.pending(clockNodeKind.migrations, in: connection).map(\.component) == ["clock"])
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
