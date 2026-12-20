import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

@Test(.timeLimit(.minutes(1)), .diagRecorded) func createsAnOwnerOnlyWALDatabaseStampedWithItsKind() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  try database.withConnection { connection in
    try connection.run("INSERT INTO notes (body) VALUES (?1)", .text("hello"))
    #expect(try connection.row("PRAGMA journal_mode") { try $0.text(0) } == "wal")
    #expect(try connection.row("PRAGMA synchronous") { try $0.integer(0) } == 2)
    #expect(try connection.row("PRAGMA locking_mode") { try $0.text(0) } == "exclusive")
    #expect(
      try connection.row("PRAGMA application_id") { try $0.integer(0) } == Int64(TestKinds.applicationID))
  }
  #expect(try directory.mode(of: directory.file("notes.sqlite")) == 0o600)
  // Exclusive locking keeps the WAL index in memory: no shared-memory file.
  #expect(!FileManager.default.fileExists(atPath: directory.file("notes.sqlite-shm")))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func stateSurvivesClosingAndReopening() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
    try database.withConnection { try $0.run("INSERT INTO notes (body) VALUES ('kept')") }
  }
  let reopened = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 200)
  #expect(try reopened.withConnection { try $0.row("SELECT body FROM notes") { try $0.text(0) } } == "kept")
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSecondOpenerOfTheSameStateDirectoryIsRefused() throws {
  let directory = try TemporaryDirectory()
  let first = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  #expect(throws: StorageError.alreadyOpenInThisProcess) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100, busyTimeoutMilliseconds: noWait)
  }
  _ = first
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theLockIsReleasedWhenTheDatabaseIsReleased() throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100) }
  _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100, busyTimeoutMilliseconds: noWait)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [0o750, 0o705, 0o770, 0o701])
func aStateDirectoryOpenToOthersIsRefused(mode: Int) throws {
  let directory = try TemporaryDirectory()
  chmod(directory.path, mode_t(mode))
  #expect(throws: StorageError.insecurePermissions(path: directory.path)) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDatabaseFileOpenToOthersIsRefused() throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100) }
  chmod(directory.file("notes.sqlite"), 0o644)
  #expect(throws: StorageError.insecurePermissions(path: directory.file("notes.sqlite"))) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSymlinkedDatabasePathIsRefused() throws {
  let directory = try TemporaryDirectory()
  let elsewhere = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.notesV1, in: elsewhere.path, at: 100) }
  symlink(elsewhere.file("notes.sqlite"), directory.file("notes.sqlite"))
  #expect(throws: StorageError.symbolicLinkInPath(path: directory.file("notes.sqlite"))) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSymlinkedStateDirectoryIsRefused() throws {
  let directory = try TemporaryDirectory()
  let link = directory.file("state")
  let target = directory.file("real")
  mkdir(target, 0o700)
  symlink(target, link)
  #expect(throws: StorageError.symbolicLinkInPath(path: link)) {
    try StateDatabase.open(TestKinds.notesV1, in: link, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aMissingStateDirectoryIsRefusedNotCreated() throws {
  let directory = try TemporaryDirectory()
  let missing = directory.file("missing")
  #expect(throws: StorageError.io(path: missing, errno: ENOENT)) {
    try StateDatabase.open(TestKinds.notesV1, in: missing, at: 100)
  }
  #expect(!FileManager.default.fileExists(atPath: missing))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDatabaseOfAnotherKindIsRefused() throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(TestKinds.other, in: directory.path, at: 100) }
  #expect(throws: StorageError.foreignDatabase) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anUnstampedDatabaseWithTablesIsRefused() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("notes.sqlite")
  // Another application's SQLite file: no application id, but it has tables.
  #expect(FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]))
  try SQLiteFixture.createTable(at: path)
  #expect(throws: StorageError.foreignDatabase) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFileThatIsNotSQLiteIsRefused() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("notes.sqlite")
  let garbage = Data(repeating: 0x41, count: 8192)
  #expect(
    FileManager.default.createFile(atPath: path, contents: garbage, attributes: [.posixPermissions: 0o600]))
  #expect(throws: StorageError.foreignDatabase) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStateDirectoryReachedThroughASymbolicLinkIsRefused() throws {
  let directory = try TemporaryDirectory()
  let real = directory.file("real")
  mkdir(real, 0o700)
  mkdir("\(real)/state", 0o700)
  symlink(real, directory.file("link"))
  let throughLink = directory.file("link") + "/state"
  // Our own check names the link, whatever the SQLite build does with symbolic links.
  #expect(throws: StorageError.symbolicLinkInPath(path: directory.file("link"))) {
    try StateDatabase.open(TestKinds.notesV1, in: throughLink, at: 100)
  }
  #expect(throws: StorageError.symbolicLinkInPath(path: directory.file("link"))) {
    try OwnerOnlyPath.checkDirectory(throughLink)
  }
}

/// A directory to create through a symbolic link is refused before anything is created where the link points.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStateDirectoryIsNotCreatedThroughASymbolicLink() throws {
  let directory = try TemporaryDirectory()
  let real = directory.file("real")
  mkdir(real, 0o700)
  symlink(real, directory.file("link"))
  #expect(throws: StorageError.symbolicLinkInPath(path: directory.file("link"))) {
    try OwnerOnlyPath.ensureDirectory(directory.file("link") + "/state")
  }
  #expect(!FileManager.default.fileExists(atPath: "\(real)/state"))
}

// POSIX advisory locks belong to the process, and closing any descriptor on the file drops all of them (on
// Linux; the macOS SQLite build was not affected when probed). So a second open in the same process is refused
// before anything opens the file: here the file's permissions are broken, and the refusal still names the
// open database rather than the permissions, which checking the file would have reported.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSecondOpenInTheSameProcessIsRefusedBeforeTouchingTheFile() throws {
  let directory = try TemporaryDirectory()
  let first = try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100)
  chmod(directory.file("notes.sqlite"), 0o644)
  #expect(throws: StorageError.alreadyOpenInThisProcess) {
    try StateDatabase.open(TestKinds.notesV1, in: directory.path, at: 100, busyTimeoutMilliseconds: noWait)
  }
  #expect(throws: StorageError.alreadyOpenInThisProcess) {
    try Snapshots.restore(TestKinds.notesV1, in: directory.path, snapshot: nil, at: 100)
  }
  _ = first
}
