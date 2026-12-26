import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteStorage

/// A node's database with a replay store and a roster chain, as a worker's will have; "NODE" in the header.
let rosterNodeKind = DatabaseKind(
  name: "node", applicationID: 0x4E4F_4445, migrations: SQLiteReplayStore.migrations + RosterStore.migrations)

/// A roster store on a node database in its own directory, with a test fleet whose chain the tests extend.
private struct Node {
  let fleet: Fleet
  let directory: TemporaryDirectory
  let database: Database
  let store: RosterStore

  init(trust: Fleet.Trust = .development) throws {
    fleet = try Fleet(trust: trust)
    directory = try TemporaryDirectory()
    database = try StateDatabase.open(rosterNodeKind, in: directory.path, at: Fleet.start)
    store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  }

  /// Versions 1 to `count` of the fleet's chain.
  func chain(_ count: Int) throws -> [VerifiedRoster] {
    var rosters = [fleet.roster]
    while rosters.count < count {
      rosters.append(
        try fleet.successor(of: rosters[rosters.count - 1]) { $0.minimumEngineVersion = "0.0.\($0.version)" })
    }
    return rosters
  }

  /// Adopts every roster in `rosters`, then a checkpoint of the last.
  @discardableResult
  func adopt(_ rosters: [VerifiedRoster]) throws -> HeldRoster {
    let adopted = store.adopt(sequence: rosters.map(\.encoded), onto: nil)
    #expect(adopted.refusal == nil)
    let held = try #require(adopted.held)
    return try store.adoptCheckpoint(try fleet.checkpoint(of: held.head), onto: held)
  }

  func tamper(_ sql: StaticString, _ values: [SQLiteValue] = []) throws {
    try database.withConnection { connection in
      try connection.execute(
        "DROP TRIGGER rosters_no_update; DROP TRIGGER rosters_no_delete; PRAGMA foreign_keys = OFF")
      try connection.run(sql, values)
    }
  }

  func scalar(_ sql: StaticString) throws -> Int64 {
    try database.withConnection { connection in try connection.row(sql) { try $0.integer(0) } ?? 0 }
  }
}

// MARK: - Migration

@Test(.timeLimit(.minutes(1))) func theRosterMigrationsAreAsShipped() throws {
  let node = try Node()
  let checksums = try node.database.withConnection { connection in
    try connection.rows(
      "SELECT version, lower(hex(checksum)) FROM schema_migrations WHERE component = 'roster' ORDER BY version"
    ) { "\(try $0.integer(0)) \(try $0.text(1))" }
  }
  #expect(
    checksums == [
      "1 592434a45a9d89dbc778de689fa874545da4ffcbd4dd6bf90277a37300a3777f",
      "2 38a1c6e383195d1c3ffbceea5d0abcc0608c0ac4f5ff636facd01b3edda5c95e",
    ])
}

@Test(.timeLimit(.minutes(1))) func reopeningANodeDatabaseAppliesNothingMore() throws {
  let directory = try TemporaryDirectory()
  _ = try StateDatabase.open(rosterNodeKind, in: directory.path, at: Fleet.start)
  let reopened = try StateDatabase.open(rosterNodeKind, in: directory.path, at: Fleet.start + 1)
  #expect(try reopened.withConnection { try Migrator.pending(rosterNodeKind.migrations, in: $0) }.isEmpty)
  #expect(try Snapshots.list(rosterNodeKind, in: directory.path).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func anInterruptedRosterMigrationLeavesNoTraceAndRunsAgain() throws {
  let connection = try Connection.openInMemory()
  try Migrator.apply(SQLiteReplayStore.migrations, to: connection, at: Fleet.start)
  // Something in the way part-way through: the migration fails after its first statement.
  try connection.execute("CREATE TABLE roster_checkpoint (x INTEGER)")
  #expect(throws: (any Error).self) {
    try Migrator.apply(RosterStore.migrations, to: connection, at: Fleet.start)
  }
  #expect(
    try Migrator.pending(rosterNodeKind.migrations, in: connection).map { "\($0.component) \($0.version)" }
      == ["roster 1", "roster 2"])
  #expect(
    try connection.row("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'rosters%'") { try $0.integer(0) }
      == 0)
  try connection.execute("DROP TABLE roster_checkpoint")
  try Migrator.apply(
    try Migrator.pending(rosterNodeKind.migrations, in: connection), to: connection, at: Fleet.start)
  #expect(try Migrator.pending(rosterNodeKind.migrations, in: connection).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func theStoredChainIsAppendOnlyAndChained() throws {
  let node = try Node()
  let rosters = try node.chain(2)
  try node.adopt(rosters)
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE rosters SET accepted_at = 0") }, { try $0.run("DELETE FROM rosters") },
    {
      // A third roster that does not name the head.
      try $0.run(
        """
        INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
        VALUES (3, ?1, ?1, 1, 0, 1, x'00', 0)
        """, [.blob(Data(repeating: 9, count: 32))])
    },
    {
      // A version that does not increase.
      try $0.run(
        """
        INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
        VALUES (2, ?1, ?2, 1, 0, 1, x'00', 0)
        """, [.blob(Data(repeating: 9, count: 32)), .blob(rosters[1].contentHash)])
    },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try node.database.withConnection(change) }
  }
}

private let storedRosters: StaticString = """
  SELECT json_array(version, hex(content_hash), hex(previous_hash), epoch, issued_at, development, hex(object),
    accepted_at)
  FROM rosters ORDER BY version
  """

/// A replace is refused on either key: a roster's version, which the chain refuses as well, or its content hash
/// under the next version, which chains on the head and so only the replace guard stops.
@Test(.timeLimit(.minutes(1))) func theStoredChainRefusesAReplace() throws {
  let node = try Node()
  let rosters = try node.chain(3)
  let held = try node.adopt(Array(rosters.prefix(2)))
  for replace: StaticString in [
    "INSERT OR REPLACE INTO rosters SELECT * FROM rosters WHERE version = 2",
    "REPLACE INTO rosters SELECT * FROM rosters WHERE version = 1",
  ] {
    let replaced = try outcome(of: replace, in: node.database, rows: storedRosters)
    #expect(replaced.refusal != nil)
    #expect(replaced.rowsUnchanged)
  }
  for replace: StaticString in [
    """
    INSERT OR REPLACE INTO rosters
      (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
    SELECT version + 1, content_hash, content_hash, epoch, issued_at, development, object, 0
    FROM rosters ORDER BY version DESC LIMIT 1
    """,
    """
    REPLACE INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
    SELECT version + 1, content_hash, content_hash, epoch, issued_at, development, object, 0
    FROM rosters ORDER BY version DESC LIMIT 1
    """,
  ] {
    #expect(
      try outcome(of: replace, in: node.database, rows: storedRosters) == .refused("rosters is append-only"))
  }
  #expect(try node.store.adopt(rosters[2].encoded, onto: held).adopted)
  #expect(try node.store.load().chainLength == 3)
}

/// The stored chain refuses a replace on every key, read from the schema and tried on a stored chain.
@Test(.timeLimit(.minutes(1))) func everyAppendOnlyRosterTableRefusesAReplace() throws {
  let node = try Node()
  try node.adopt(try node.chain(2))
  try node.database.withConnection { connection throws in
    #expect(try appendOnlyTables(in: connection) == ["rosters"])
    #expect(try checkReplaceGuards(in: connection) == .passed)
  }
}

/// Roster migration 2 only adds the replace guard: a chain stored before it is kept, after a snapshot, and loads
/// again with its checkpoint.
@Test(.timeLimit(.minutes(1))) func theReplaceGuardAppliesToAStoredChain() throws {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  let firstRelease = DatabaseKind(
    name: rosterNodeKind.name, applicationID: rosterNodeKind.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1)))
  let rosters = [fleet.roster, try fleet.successor(of: fleet.roster) { $0.minimumEngineVersion = "0.0.2" }]
  let stored: [String]
  do {
    let database = try StateDatabase.open(firstRelease, in: directory.path, at: Fleet.start)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
    let held = try #require(store.adopt(sequence: rosters.map(\.encoded), onto: nil).held)
    _ = try store.adoptCheckpoint(try fleet.checkpoint(of: held.head), onto: held)
    stored = try database.withConnection { try $0.rows(storedRosters) { try $0.text(0) } }
    #expect(
      try database.withConnection { try keysOpenToReplace(in: $0) } == [
        "rosters (content_hash)", "rosters (version)",
      ])
  }
  let database = try StateDatabase.open(rosterNodeKind, in: directory.path, at: Fleet.start + 10)
  #expect(try Snapshots.list(rosterNodeKind, in: directory.path).count == 1)
  #expect(try database.withConnection { try $0.rows(storedRosters) { try $0.text(0) } } == stored)
  #expect(try database.withConnection { try keysOpenToReplace(in: $0) } == [])
  let loaded = try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock).load()
  #expect(loaded.chainLength == 2)
  #expect(loaded.held?.checkpoint != nil)
}

// MARK: - Adopting and loading

@Test(.timeLimit(.minutes(1))) func anAdoptedChainLoadsWithItsCheckpoint() throws {
  let node = try Node(trust: .production)
  #expect(try node.store.load().held == nil)
  let rosters = try node.chain(3)
  let held = try node.adopt(rosters)
  let month: Int64 = 30 * 86_400
  node.fleet.clock.advance(by: TimeInterval(month))
  let loaded = try node.store.load()
  #expect(loaded.held?.head.contentHash == rosters[2].contentHash)
  #expect(loaded.held?.checkpoint == held.checkpoint)
  #expect(loaded.chainLength == 3)
  #expect(loaded.checkpointRefusal == nil)
  let issuedAt = try #require(held.checkpoint?.issuedAt)
  #expect(loaded.held?.staleness.age(at: issuedAt + month) == month)
}

@Test(.timeLimit(.minutes(1))) func onlyTheStoredBytesAgainAreARepeat() throws {
  let node = try Node()
  let held = try node.adopt(try node.chain(1))
  #expect(!(try node.store.adopt(node.fleet.roster.encoded, onto: held).adopted))
  // Other signature bytes over the same content are checked like a new object: spent.
  #expect(throws: RosterStoreError.roster(.object(.replayed))) {
    try node.store.adopt(try mirrored(node.fleet.roster.encoded), onto: held)
  }
  #expect(try node.scalar("SELECT count(*) FROM rosters") == 1)
  let checkpoint = try #require(held.checkpoint)
  #expect(try node.store.adoptCheckpoint(checkpoint.encoded, onto: held).checkpoint == checkpoint)
  #expect(throws: RosterStoreError.checkpoint(.object(.replayed))) {
    try node.store.adoptCheckpoint(try mirrored(checkpoint.encoded), onto: held)
  }
  // Every heartbeat reply carries the newest checkpoint until there is a newer one, expired or not.
  node.fleet.clock.advance(by: 3600)
  #expect(try node.store.adoptCheckpoint(checkpoint.encoded, onto: held).checkpoint == checkpoint)
}

// A failure after the replay record and before the row rolls both back: the roster is not spent.
@Test(.timeLimit(.minutes(1))) func adoptingARosterRecordsItAndStoresItTogether() throws {
  let node = try Node()
  try node.database.withConnection { connection in
    try connection.execute(
      "CREATE TEMP TRIGGER fail_roster BEFORE INSERT ON rosters BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  #expect(throws: RosterStoreError.storeUnavailable) {
    try node.store.adopt(node.fleet.roster.encoded, onto: nil)
  }
  #expect(try node.scalar("SELECT count(*) FROM replay_entries") == 0)
  try node.database.withConnection { try $0.execute("DROP TRIGGER temp.fail_roster") }
  #expect(try node.store.adopt(node.fleet.roster.encoded, onto: nil).adopted)
  #expect(try node.scalar("SELECT count(*) FROM replay_entries") == 1)
}

// The store tells its owner the error behind `store_unavailable`, which the thrown error does not carry.
@Test(.timeLimit(.minutes(1))) func aStoreFailureIsToldToTheOwnerWithItsError() throws {
  let node = try Node()
  try node.database.withConnection { connection in
    try connection.execute(
      "CREATE TEMP TRIGGER fail_roster BEFORE INSERT ON rosters BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  let told = Mutex<[SQLiteError]>([])
  let store = RosterStore(
    database: node.database, trust: node.fleet.fleetTrust, clock: node.fleet.clock,
    storeFailed: { error in told.withLock { $0 += [error as? SQLiteError].compactMap { $0 } } })
  #expect(throws: RosterStoreError.storeUnavailable) { try store.adopt(node.fleet.roster.encoded, onto: nil) }
  #expect(told.withLock { $0.map(\.kind) } == [.constraint])
}

@Test(.timeLimit(.minutes(1))) func aSequenceStopsAtItsFirstRefusalAndKeepsWhatCameBefore() throws {
  let node = try Node()
  let rosters = try node.chain(4)
  let adopted = node.store.adopt(
    sequence: [rosters[0], rosters[1], rosters[3], rosters[2]].map(\.encoded), onto: nil)
  #expect(adopted.held?.head.rosterVersion == 2)
  #expect(adopted.refusal?.index == 2)
  #expect(adopted.refusal?.error == .roster(.object(.rosterStale)))
  #expect(adopted.held?.checkpoint == nil)
}

@Test(.timeLimit(.minutes(1))) func aNodeKeepsItsNewestCheckpointAndNeverMovesBack() throws {
  let node = try Node()
  let held = try node.adopt(try node.chain(2))
  let newer = try #require(held.checkpoint)
  let older = try node.fleet.checkpoint(of: held.head, issuedAt: newer.issuedAt - 60)
  let afterOlder = try node.store.adoptCheckpoint(older, onto: held)
  #expect(afterOlder.checkpoint == newer)
  #expect(try node.store.load().held?.checkpoint == newer)
  let repeated = try node.store.adoptCheckpoint(newer.encoded, onto: held)
  #expect(repeated.checkpoint == newer)
  #expect(throws: RosterStoreError.checkpoint(.object(.replayed))) {
    try node.store.adoptCheckpoint(older, onto: held)
  }
}

@Test(.timeLimit(.minutes(1))) func adoptingANewerRosterLeavesTheNodeStaleUntilItsCheckpoint() throws {
  let node = try Node()
  let rosters = try node.chain(3)
  let held = try node.adopt(Array(rosters.prefix(2)))
  let next = try node.store.adopt(rosters[2].encoded, onto: held)
  #expect(next.held?.checkpoint == nil)
  #expect(next.held?.staleness.permits(.other, at: Fleet.start) == false)
  let loaded = try node.store.load()
  #expect(loaded.held?.checkpoint == nil)
  #expect(loaded.checkpointRefusal == nil)
}

@Test(.timeLimit(.minutes(1))) func aHeldRosterKeepsOnlyACheckpointNamingIt() throws {
  let node = try Node()
  let rosters = try node.chain(2)
  let fork = try node.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  let checkpoint = try node.fleet.fleetTrust
    .checkpointVerifier(clock: node.fleet.clock, replayStore: InMemoryReplayStore())
    .verify(try node.fleet.checkpoint(of: rosters[1]), current: rosters[1], highestEpochSeen: 1)
  #expect(HeldRoster(head: rosters[1], checkpoint: checkpoint).checkpoint == checkpoint)
  #expect(fork.rosterVersion == checkpoint.rosterVersion)
  #expect(HeldRoster(head: fork, checkpoint: checkpoint).checkpoint == nil)
}

@Test(.timeLimit(.minutes(1))) func rostersAreDeliveredOldestFirstWithinABudgetAndAtLeastOne() throws {
  let node = try Node()
  let rosters = try node.chain(4)
  try node.adopt(rosters)
  func delivered(after version: UInt64, budget: Int) throws -> [Data] {
    try node.database.withConnection { try RosterStore.rosters(after: version, budget: budget, in: $0) }
  }
  #expect(try delivered(after: 0, budget: 1 << 20) == rosters.map(\.encoded))
  #expect(try delivered(after: 2, budget: 1 << 20) == rosters.suffix(2).map(\.encoded))
  #expect(try delivered(after: 4, budget: 1 << 20).isEmpty)
  #expect(try delivered(after: 1, budget: 1) == [rosters[1].encoded])
  let two = rosters[1].encoded.count + rosters[2].encoded.count
  #expect(try delivered(after: 1, budget: two) == [rosters[1].encoded, rosters[2].encoded])
  #expect(try delivered(after: 1, budget: two - 1) == [rosters[1].encoded])
}

// MARK: - Tampering, found when the chain is re-verified

@Test(.timeLimit(.minutes(1))) func aTamperedStoredRosterIsRefusedOnLoad() throws {
  let node = try Node()
  let rosters = try node.chain(3)
  try node.adopt(rosters)
  var tampered = rosters[1].encoded
  tampered[tampered.count - 10] ^= 0x01
  try node.tamper("UPDATE rosters SET object = ?1 WHERE version = 2", [.blob(tampered)])
  #expect(throws: RosterLoadError(version: 2, reason: .refused(.object(.invalidSignature)))) {
    try node.store.load()
  }
}

@Test(.timeLimit(.minutes(1))) func aStoredColumnThatDisagreesWithItsRosterIsRefusedOnLoad() throws {
  let node = try Node()
  try node.adopt(try node.chain(3))
  try node.tamper("UPDATE rosters SET issued_at = issued_at + 1 WHERE version = 3")
  #expect(throws: RosterLoadError(version: 3, reason: .columnsDisagree)) { try node.store.load() }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "UPDATE rosters SET previous_hash = zeroblob(32) WHERE version = 3",
    "UPDATE rosters SET epoch = epoch + 1 WHERE version = 3",
    "UPDATE rosters SET development = 1 - development WHERE version = 3",
  ] as [StaticString])
func everyStoredColumnMustAgreeWithItsRoster(tampering: StaticString) throws {
  let node = try Node()
  try node.adopt(try node.chain(3))
  try node.tamper(tampering)
  #expect(throws: RosterLoadError(version: 3, reason: .columnsDisagree)) { try node.store.load() }
}

@Test(.timeLimit(.minutes(1))) func aRosterRemovedFromTheMiddleIsRefusedOnLoad() throws {
  let node = try Node()
  try node.adopt(try node.chain(3))
  try node.tamper("DELETE FROM rosters WHERE version = 2")
  #expect(throws: RosterLoadError(version: 3, reason: .refused(.object(.rosterStale)))) {
    try node.store.load()
  }
}

@Test(.timeLimit(.minutes(1))) func aReplacedGenesisOrAChangedTrustIsRefusedOnLoad() throws {
  let node = try Node()
  try node.adopt(try node.chain(2))
  let elsewhere = try Fleet(keys: .fresh)
  let otherTrust = RosterStore(database: node.database, trust: elsewhere.fleetTrust, clock: node.fleet.clock)
  #expect(throws: RosterLoadError(version: 1, reason: .refused(.object(.invalidSignature)))) {
    try otherTrust.load()
  }
  let production = try Fleet(trust: .production, keys: .fresh)
  #expect(throws: RosterLoadError(version: 1, reason: .refused(.object(.developmentSignerNotAccepted)))) {
    try RosterStore(database: node.database, trust: production.fleetTrust, clock: node.fleet.clock).load()
  }
  try node.tamper("UPDATE rosters SET object = ?1 WHERE version = 1", [.blob(elsewhere.roster.encoded)])
  #expect(throws: RosterLoadError(version: 1, reason: .refused(.object(.invalidSignature)))) {
    try node.store.load()
  }
}

@Test(.timeLimit(.minutes(1))) func aTamperedCheckpointIsDroppedAndTheNodeIsStale() throws {
  let node = try Node()
  try node.adopt(try node.chain(2))
  try node.database.withConnection { connection in
    var object = try #require(try connection.row("SELECT object FROM roster_checkpoint") { try $0.blob(0) })
    object[object.count - 1] ^= 0x01
    try connection.run("UPDATE roster_checkpoint SET object = ?1", [.blob(object)])
  }
  let loaded = try node.store.load()
  #expect(loaded.held?.head.rosterVersion == 2)
  #expect(loaded.held?.checkpoint == nil)
  #expect(loaded.checkpointRefusal != nil)
  #expect(loaded.held?.staleness.permits(.other, at: Fleet.start) == false)
}

// Removing the newest rows is not detectable from the chain; the checkpoint no longer counts, so the node is
// stale and stops taking work within the bounds.
@Test(.timeLimit(.minutes(1))) func aTruncatedChainLoadsItsOlderHeadAsStale() throws {
  let node = try Node()
  try node.adopt(try node.chain(3))
  try node.tamper("DELETE FROM rosters WHERE version = 3")
  let loaded = try node.store.load()
  #expect(loaded.held?.head.rosterVersion == 2)
  #expect(loaded.checkpointRefusal == .object(.rosterStale))
  #expect(loaded.held?.staleness.age(at: Fleet.start) == nil)
}

/// What a node that went back to an older engine prints when its stored chain is refused.
@Test(.timeLimit(.minutes(1))) func aLoadRefusedForTheEngineVersionNamesBothVersions() {
  let error = RosterLoadError(
    version: 3, reason: .refused(.engineTooOld(minimum: "2.0.0", engine: "1.0.0")))
  #expect(
    error.description
      == "roster version 3: engine_too_old (the roster needs engine 2.0.0 or later; this engine is 1.0.0)")
}
