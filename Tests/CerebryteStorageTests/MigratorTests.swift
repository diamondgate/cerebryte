import CerebryteStorage
import Foundation
import Testing

private func ledger(_ connection: Connection) throws -> [String] {
  try connection.rows("SELECT component, version FROM schema_migrations ORDER BY component, version") {
    row in "\(try row.text(0))/\(try row.integer(1))"
  }
}

private func tableExists(_ name: String, in connection: Connection) throws -> Bool {
  try connection.row("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1", [.text(name)]) { _ in
    true
  }
    ?? false
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func migrationsApplyInOrderAndReRunningIsANoOp() throws {
  let connection = try Connection.openInMemory()
  let list = [TestKinds.v1, TestKinds.v2]
  try Migrator.apply(try Migrator.pending(list, in: connection), to: connection, at: 100)
  #expect(try ledger(connection) == ["notes/1", "notes/2"])
  #expect(try Migrator.pending(list, in: connection).isEmpty)
  try connection.run("INSERT INTO notes (body, pinned) VALUES ('x', 1)")
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func laterMigrationsKeepEarlierData() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply(try Migrator.pending([TestKinds.v1], in: connection), to: connection, at: 100)
  try connection.run("INSERT INTO notes (body) VALUES ('before v2')")
  try Migrator.apply(
    try Migrator.pending([TestKinds.v1, TestKinds.v2], in: connection), to: connection, at: 200)
  #expect(
    try connection.row("SELECT body, pinned FROM notes") { "\(try $0.text(0)) \(try $0.integer(1))" }
      == "before v2 0")
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    [TestKinds.v2],
    [TestKinds.v1, TestKinds.v1],
    [TestKinds.v2, TestKinds.v1],
  ])
func migrationListsWithGapsDuplicatesOrDisorderAreRefused(list: [Migration]) throws {
  let connection = try Connection.openInMemory()
  #expect(throws: StorageError.invalidMigrationList) { try Migrator.pending(list, in: connection) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aMigrationThatFailsPartWayLeavesNoTraceAndCanBeRetried() throws {
  let connection = try Connection.openInMemory()
  let broken = Migration(
    component: "notes", version: 1,
    sql: "CREATE TABLE notes (id INTEGER PRIMARY KEY) STRICT; CREATE TABLE notes (again INTEGER) STRICT")
  #expect(throws: StorageError.self) { try Migrator.apply([broken], to: connection, at: 100) }
  #expect(try !tableExists("notes", in: connection))
  #expect(try ledger(connection).isEmpty)
  try Migrator.apply(try Migrator.pending([TestKinds.v1], in: connection), to: connection, at: 200)
  #expect(try ledger(connection) == ["notes/1"])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anEditedShippedMigrationIsRefused() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply([TestKinds.v1], to: connection, at: 100)
  let edited = Migration(
    component: "notes", version: 1, sql: "CREATE TABLE notes (id INTEGER PRIMARY KEY) STRICT")
  #expect(throws: StorageError.migrationChecksumMismatch(component: "notes", version: 1)) {
    try Migrator.pending([edited], in: connection)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDatabaseFromANewerEngineIsRefused() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply([TestKinds.v1, TestKinds.v2], to: connection, at: 100)
  #expect(throws: StorageError.schemaNewerThanEngine(component: "notes", version: 2)) {
    try Migrator.pending([TestKinds.v1], in: connection)
  }
  let unknownComponent = Migration(
    component: "other", version: 1, sql: "CREATE TABLE other (x INTEGER) STRICT")
  let second = try Connection.openInMemory()
  try Migrator.apply([TestKinds.v1, unknownComponent], to: second, at: 100)
  #expect(throws: StorageError.schemaNewerThanEngine(component: "other", version: 1)) {
    try Migrator.pending([TestKinds.v1], in: second)
  }
}
