import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

/// Both stores must behave identically; these cases mirror CerebryteProtocolTests/ReplayStoreTests.
enum StoreKind: String, CaseIterable, CustomTestStringConvertible {
  case memory, sqlite

  var testDescription: String { rawValue }

  func make() throws -> any ReplayStore {
    switch self {
    case .memory: return InMemoryReplayStore()
    case .sqlite: return try makeSQLiteReplayStore().store
    }
  }
}

func makeSQLiteReplayStore() throws -> (store: SQLiteReplayStore, database: Database) {
  let connection = try Connection.openInMemory()
  try Migrator.apply(Migrator.pending(SQLiteReplayStore.migrations, in: connection), to: connection, at: 0)
  let database = Database(connection)
  return (SQLiteReplayStore(database: database), database)
}

private let key = ReplayKey(signer: .rosterKey("alice"), uniqueID: SignedObjectHeader.newUniqueID())

private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: StoreKind.allCases)
func firstInsertSucceedsAndASecondIsRefused(kind: StoreKind) throws {
  let store = try kind.make()
  #expect(try !store.contains(key, at: at(0)))
  #expect(try store.insert(key, retainUntil: at(100), at: at(0)))
  #expect(try store.contains(key, at: at(1)))
  #expect(try !store.insert(key, retainUntil: at(100), at: at(1)))
}

// Times compare as whole seconds, as the freshness check compares them (cerebryte#21).
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: StoreKind.allCases)
func entriesAreHeldThroughTheWholeSecondOfTheirRetentionTime(kind: StoreKind) throws {
  let store = try kind.make()
  #expect(try store.insert(key, retainUntil: at(100), at: at(0)))
  #expect(try store.contains(key, at: at(99.5)))
  #expect(try store.contains(key, at: at(100)))
  #expect(try store.contains(key, at: at(100.25)))
  #expect(try store.contains(key, at: at(100.999)))
  #expect(try !store.insert(key, retainUntil: at(200), at: at(100.999)))
  #expect(try !store.contains(key, at: at(101)))
  #expect(try store.insert(key, retainUntil: at(200), at: at(101)))
  #expect(try store.contains(key, at: at(150)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: StoreKind.allCases)
func aRetentionTimeWithinASecondHoldsThroughThatWholeSecond(kind: StoreKind) throws {
  let store = try kind.make()
  #expect(try store.insert(key, retainUntil: at(100.5), at: at(0)))
  #expect(try store.contains(key, at: at(100.999)))
  #expect(try !store.contains(key, at: at(101)))
}

// A record is pruned only once it lapsed more than the clock tolerance ago, so a wall clock stepped back by up to
// the tolerance still finds it held and cannot accept the same object again.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: StoreKind.allCases)
func aRecordIsPrunedOnlyOnceItLapsedMoreThanTheClockToleranceAgo(kind: StoreKind) throws {
  let store = try kind.make()
  let tolerance = Double(SignedObjectVerifier.clockTolerance)
  func insertAnother(at seconds: Double) throws {
    let other = ReplayKey(signer: .rosterKey("bob"), uniqueID: SignedObjectHeader.newUniqueID())
    #expect(try store.insert(other, retainUntil: at(seconds + 1), at: at(seconds)))
  }
  #expect(try store.insert(key, retainUntil: at(1000), at: at(0)))
  try insertAnother(at: 1001.2)
  #expect(try store.contains(key, at: at(1000.8)))
  try insertAnother(at: 1000 + tolerance + 0.999)
  #expect(try store.contains(key, at: at(1000.8)))
  try insertAnother(at: 1000 + tolerance + 1)
  #expect(try !store.contains(key, at: at(1000.8)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: StoreKind.allCases)
func theSameUniqueIDFromAnotherSignerIsADifferentKey(kind: StoreKind) throws {
  let store = try kind.make()
  #expect(try store.insert(key, retainUntil: at(100), at: at(0)))
  #expect(
    try store.insert(
      ReplayKey(signer: .rosterKey("bob"), uniqueID: key.uniqueID), retainUntil: at(100), at: at(0)))
  #expect(
    try store.insert(
      ReplayKey(signer: .developmentKey, uniqueID: key.uniqueID), retainUntil: at(100), at: at(0)))
  let session = SignerReference.sessionCertificate(Data(repeating: 9, count: 32))
  #expect(
    try store.insert(ReplayKey(signer: session, uniqueID: key.uniqueID), retainUntil: at(100), at: at(0)))
  #expect(
    try !store.insert(
      ReplayKey(signer: .rosterKey("bob"), uniqueID: key.uniqueID), retainUntil: at(100), at: at(0)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func sqliteEntriesSurviveARestartAndExpiredOnesArePruned() throws {
  let directory = try TemporaryDirectory()
  let kind = DatabaseKind(
    name: "replay", applicationID: TestKinds.applicationID, migrations: SQLiteReplayStore.migrations)
  do {
    let store = SQLiteReplayStore(database: try StateDatabase.open(kind, in: directory.path, at: 0))
    #expect(try store.insert(key, retainUntil: at(200), at: at(0)))
    for _ in 0..<10 {
      let other = ReplayKey(signer: .rosterKey("alice"), uniqueID: SignedObjectHeader.newUniqueID())
      #expect(try store.insert(other, retainUntil: at(10), at: at(0)))
    }
  }
  // Lapsed more than the clock tolerance ago, so pruned.
  let later = 10 + Double(SignedObjectVerifier.clockTolerance) + 1
  let database = try StateDatabase.open(kind, in: directory.path, at: Int64(later))
  let store = SQLiteReplayStore(database: database)
  #expect(try store.contains(key, at: at(later)))
  #expect(try !store.insert(key, retainUntil: at(200), at: at(later)))
  #expect(
    try store.insert(
      ReplayKey(signer: .rosterKey("carol"), uniqueID: key.uniqueID), retainUntil: at(200), at: at(later)))
  let remaining = try database.withConnection {
    try $0.row("SELECT count(*) FROM replay_entries") { try $0.integer(0) }
  }
  #expect(remaining == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func storeFailuresAreThrownSoVerificationFailsClosed() throws {
  let connection = try Connection.openInMemory()
  // No migration: the table is missing, so every call fails.
  let store = SQLiteReplayStore(database: Database(connection))
  #expect(throws: (any Error).self) { try store.contains(key, at: at(0)) }
  #expect(throws: (any Error).self) { try store.insert(key, retainUntil: at(1), at: at(0)) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func replayStoreSchemaIsAsShipped() throws {
  let schema = try makeSQLiteReplayStore().database.withConnection { connection in
    try connection.rows(
      "SELECT type || ' ' || name FROM sqlite_schema WHERE name LIKE 'replay%' ORDER BY name"
    ) { try $0.text(0) }
  }
  #expect(schema == ["table replay_entries", "index replay_entries_by_retain_until"])
}
