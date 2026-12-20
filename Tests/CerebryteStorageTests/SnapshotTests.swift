import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

private func notes(_ database: Database) throws -> [String] {
  try database.withConnection { try $0.rows("SELECT body FROM notes ORDER BY id") { try $0.text(0) } }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFreshDatabaseIsNotSnapshotted() throws {
  let directory = try TemporaryDirectory()
  _ = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 100)
  #expect(try Snapshots.list(TestKinds.notesV2, in: directory.path).isEmpty)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func migratingADatabaseWithHistorySnapshotsItFirst() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
    try database.withConnection { try $0.run("INSERT INTO notes (body) VALUES ('v1 note')") }
  }
  _ = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 200)
  let snapshots = try Snapshots.list(TestKinds.notesV2, in: directory.path)
  #expect(snapshots == ["notes-000000000200-pre-migration.sqlite"])
  let snapshotPath = "\(Snapshots.directory(in: directory.path))/\(snapshots[0])"
  #expect(try directory.mode(of: snapshotPath) == 0o600)
  #expect(try directory.mode(of: Snapshots.directory(in: directory.path)) == 0o700)
  // One self-contained file.
  let leftovers = try FileManager.default.contentsOfDirectory(atPath: Snapshots.directory(in: directory.path))
  #expect(leftovers == snapshots)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func restoringRollsBackToTheSnapshotAndSavesTheCurrentStateFirst() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
    try database.withConnection { try $0.run("INSERT INTO notes (body) VALUES ('v1 note')") }
  }
  do {
    let migrated = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 200)
    try migrated.withConnection { try $0.run("INSERT INTO notes (body, pinned) VALUES ('v2 note', 1)") }
  }
  // The older engine refuses the migrated database...
  #expect(throws: StorageError.schemaNewerThanEngine(component: "notes", version: 2)) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 300)
  }
  // ...until the pre-migration snapshot is restored.
  let result = try Snapshots.restore(TestKinds.notesV1, in: directory.path, snapshot: nil, at: 300)
  #expect(result.restored == "notes-000000000200-pre-migration.sqlite")
  #expect(result.savedCurrentAs == "notes-000000000300-pre-restore.sqlite")
  let restored = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 400)
  #expect(try notes(restored) == ["v1 note"])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func restoringWhileTheDatabaseIsInUseIsRefused() throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100) }
  let running = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 200)
  #expect(throws: StorageError.alreadyOpenInThisProcess) {
    try Snapshots.restore(
      TestKinds.notesV1, in: directory.path, snapshot: nil, at: 300, busyTimeoutMilliseconds: noWait)
  }
  _ = running
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, .enabled(if: FileManager.default.isExecutableFile(atPath: sqliteTool)))
func aDatabaseLockedByAnotherProcessIsRefused() throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100) }
  // Another process holds an exclusive transaction open until its input closes.
  let holder = Process()
  let input = Pipe()
  let output = Pipe()
  holder.executableURL = URL(fileURLWithPath: sqliteTool)
  holder.arguments = [directory.file("notes.sqlite")]
  holder.standardInput = input
  holder.standardOutput = output
  try holder.run()
  defer {
    try? input.fileHandleForWriting.close()
    holder.waitUntilExit()
  }
  input.fileHandleForWriting.write(Data("BEGIN EXCLUSIVE;\nSELECT 'held';\n".utf8))
  #expect(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) == "held\n")
  #expect(throws: StorageError.lockedByAnotherProcess) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 200, busyTimeoutMilliseconds: noWait)
  }
  #expect(throws: StorageError.lockedByAnotherProcess) {
    try Snapshots.restore(
      TestKinds.notesV1, in: directory.path, snapshot: nil, at: 300, busyTimeoutMilliseconds: noWait)
  }
}

private let sqliteTool = "/usr/bin/sqlite3"

@Test(.timeLimit(.minutes(1)), .diagRecorded) func restoreNeedsAKnownBareSnapshotName() throws {
  let directory = try TemporaryDirectory()
  #expect(throws: StorageError.noSnapshot) {
    try Snapshots.restore(TestKinds.notesV1, in: directory.path, snapshot: nil, at: 100)
  }
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100) }
  do { _ = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 200) }
  for name in ["../notes.sqlite", "notes-missing.sqlite", "/etc/passwd"] {
    #expect(throws: StorageError.invalidSnapshotName) {
      try Snapshots.restore(TestKinds.notesV1, in: directory.path, snapshot: name, at: 300)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSnapshotOfAnotherKindIsNeverRestored() throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100) }
  // A genuine snapshot, of a database with another application id.
  let foreign = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.other, in: foreign.path, at: 100) }
  do { _ = try StateDatabase.open(TestKinds.otherV2, in: foreign.path, at: 200) }
  let foreignSnapshot = try #require(try Snapshots.list(TestKinds.otherV2, in: foreign.path).first)
  let snapshots = Snapshots.directory(in: directory.path)
  mkdir(snapshots, 0o700)
  try FileManager.default.copyItem(
    atPath: "\(Snapshots.directory(in: foreign.path))/\(foreignSnapshot)",
    toPath: "\(snapshots)/notes-1-planted.sqlite")
  #expect(throws: StorageError.foreignDatabase) {
    try Snapshots.restore(TestKinds.notesV1, in: directory.path, snapshot: "notes-1-planted.sqlite", at: 300)
  }
}

/// The notes database at version 1 with one note, restorable from its pre-migration snapshot, as a kind whose
/// restore holds replay records the notes schema has no table for, so writing them fails.
private func notesRestoringIntoNoReplayTable(
  in directory: TemporaryDirectory, beforeCopying: @escaping @Sendable () throws -> Void = {}
) throws -> DatabaseKind {
  do {
    let database = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
    try database.withConnection { try $0.run("INSERT INTO notes (body) VALUES ('v1 note')") }
  }
  do {
    let migrated = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 200)
    try migrated.withConnection { try $0.run("INSERT INTO notes (body, pinned) VALUES ('v2 note', 1)") }
  }
  return DatabaseKind(
    name: TestKinds.notesV2.name, applicationID: TestKinds.applicationID,
    migrations: TestKinds.notesV2.migrations,
    replayHolds: { _, _ in
      try beforeCopying()
      return [ReplayHold(signer: Data("signer".utf8), uniqueID: Data(count: 16), retainUntil: 1_000)]
    })
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRestoreThatCannotHoldItsReplayRecordsPutsTheCurrentStateBack() throws {
  let directory = try TemporaryDirectory()
  let kind = try notesRestoringIntoNoReplayTable(in: directory)
  #expect(throws: StorageError.self) {
    try Snapshots.restore(
      kind, in: directory.path, snapshot: "notes-000000000200-pre-migration.sqlite", at: 300)
  }
  let current = try StateDatabase.open(TestKinds.notesV2, in: directory.path, at: 400)
  #expect(try notes(current) == ["v1 note", "v2 note"])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRestoreWhoseRollbackAlsoFailsReportsBothAndTheSnapshotToRestore() throws
{
  let directory = try TemporaryDirectory()
  let saved = "notes-000000000300-pre-restore.sqlite"
  let savedPath = "\(Snapshots.directory(in: directory.path))/\(saved)"
  // The saved current state is damaged before the rollback can copy it back.
  let kind = try notesRestoringIntoNoReplayTable(in: directory) {
    try Data(repeating: 0x55, count: 8192).write(to: URL(fileURLWithPath: savedPath))
  }
  do {
    _ = try Snapshots.restore(
      kind, in: directory.path, snapshot: "notes-000000000200-pre-migration.sqlite", at: 300)
    Issue.record("the restore succeeded")
  } catch .restoreNotRolledBack(let cause, let rollback, let preRestoreSnapshot) {
    guard case .sqlite(let error) = cause else {
      Issue.record("the cause is \(cause), not the failed hold")
      return
    }
    #expect(error.message.contains("replay_entries"))
    #expect(rollback == .foreignDatabase)
    #expect(preRestoreSnapshot == saved)
  } catch {
    Issue.record("unexpected \(error)")
  }
}
