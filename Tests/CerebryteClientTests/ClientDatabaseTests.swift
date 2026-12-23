import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The client's database: its schema, its migrations as shipped, and the identity enrollment pins in it.

@Test(.timeLimit(.minutes(1))) func theClientSchemaIsAsShipped() throws {
  let database = try inMemoryClientDatabase()
  let schema = try database.withConnection { connection throws in
    try connection.rows(
      "SELECT type || ' ' || name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    ) { try $0.text(0) }
  }
  #expect(
    schema == [
      "index replay_entries_by_retain_until", "index submitted_jobs_by_recorded_at", "table identity",
      "table replay_entries",
      "table roster_checkpoint", "table rosters", "table schema_migrations", "table submitted_jobs",
      "table submitted_jobs_unfilled",
      "trigger identity_no_delete",
      "trigger identity_no_replace", "trigger identity_no_update", "trigger rosters_chain",
      "trigger rosters_no_delete", "trigger rosters_no_replace", "trigger rosters_no_update",
    ])
}

/// A shipped migration is never edited; the checksum recorded in every client database must stay this.
@Test(.timeLimit(.minutes(1))) func theClientMigrationIsAsShipped() throws {
  let database = try inMemoryClientDatabase()
  let checksums = try database.withConnection { connection throws in
    try connection.rows(
      "SELECT version, lower(hex(checksum)) FROM schema_migrations WHERE component = 'client' ORDER BY version"
    ) { "\(try $0.integer(0)) \(try $0.text(1))" }
  }
  #expect(
    checksums == [
      "1 \(pinnedClientChecksum)", "2 \(pinnedSubmittedJobsChecksum)", "3 \(pinnedRunnableUntilChecksum)",
    ])
  #expect(
    ClientDatabase.kind.migrations.map { "\($0.component) \($0.version)" } == [
      "replay 1", "roster 1", "roster 2", "client 1", "client 2", "client 3",
    ])
}

/// Recorded when each migration shipped.
private let pinnedClientChecksum = "c04528a09fe1e9dec2ca7a4a2acaf6cc6f5fc6196b7bdaa5f131f85d30b0bcc6"
private let pinnedSubmittedJobsChecksum = "f494d54e3ca28de0dc39ee970682d9cef096934da063dc49af2b0dca4cc37182"
private let pinnedRunnableUntilChecksum = "69022a0036c72a3dc64792fcf9ed43835a00457471041eb91e13de66bd0d20f2"

@Test(.timeLimit(.minutes(1))) func theClientDatabaseIsStampedOwnerOnlyAndReopeningAppliesNothing() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start)
    #expect(try ledgerRows(in: database) == 6)
  }
  #expect(try directory.mode(of: directory.file("client.sqlite")) == 0o600)
  let reopened = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 5)
  #expect(try ledgerRows(in: reopened) == 6)
  #expect(try Snapshots.list(ClientDatabase.kind, in: directory.path).isEmpty)
  #expect(ClientDatabase.applicationID == 0x4342_434C)
}

/// A state directory open to others is refused before any database in it is opened.
@Test(.timeLimit(.minutes(1))) func aClientStateDirectoryOpenToOthersIsRefused() throws {
  let directory = try TemporaryDirectory()
  #expect(chmod(directory.path, 0o750) == 0)
  #expect(throws: StorageError.insecurePermissions(path: directory.path)) {
    try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start)
  }
}

/// A database of another kind under the client's file name is never opened as the client's.
@Test(.timeLimit(.minutes(1))) func aDatabaseOfAnotherKindIsNotOpenedAsTheClients() throws {
  let directory = try TemporaryDirectory()
  let impostor = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: CoordinatorDatabase.kind.migrations)
  _ = try StateDatabase.open(impostor, in: directory.path, at: Fleet.start)
  #expect(throws: StorageError.foreignDatabase) {
    try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start)
  }
}

/// The client migration runs in one transaction with its ledger row: one that fails part-way leaves nothing, and
/// the next open runs it again from the start. A database that has history is snapshotted before it migrates, which
/// is how a rollback restores it.
@Test(.timeLimit(.minutes(1))) func anInterruptedClientMigrationLeavesNothingAndRunsAgain() throws {
  let directory = try TemporaryDirectory()
  let earlier = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: ClientDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1)))
  // Roster migration 2 runs before the client's and commits on its own, so the earlier engine refuses the
  // database left, which is read here as one with every roster migration.
  let beforeClient = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: ClientDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + RosterStore.migrations)
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    // A trigger name in the way makes the migration fail after it has created the table before it.
    try database.withConnection {
      try $0.execute("CREATE TRIGGER identity_no_delete BEFORE DELETE ON rosters BEGIN SELECT 1; END")
    }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 1)
  }
  #expect(try Snapshots.list(ClientDatabase.kind, in: directory.path).count == 1)
  #expect(throws: StorageError.self) {
    try StateDatabase.open(earlier, in: directory.path, at: Fleet.start + 2)
  }
  do {
    let database = try StateDatabase.open(beforeClient, in: directory.path, at: Fleet.start + 2)
    #expect(try tableCount("identity", in: database) == 0)
    #expect(try ledgerRows(in: database) == 3)
    try database.withConnection { try $0.execute("DROP TRIGGER identity_no_delete") }
  }
  let database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 3)
  #expect(try tableCount("identity", in: database) == 1)
  #expect(try ledgerRows(in: database) == 6)
}

/// Client migration 2 adds the record of the jobs submitted. An older client refuses the migrated database as
/// written by a newer engine, and going back is by the snapshot taken before the migration, which holds everything
/// the older client kept; migrating again from it starts clean.
@Test(.timeLimit(.minutes(1))) func theSubmittedJobsMigrationIsUndoneByItsSnapshot() throws {
  let directory = try TemporaryDirectory()
  let earlier = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: ClientDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1))
      + Array(ClientDatabase.clientMigrations.prefix(1)))
  let key = try SoftwareCompositeSigningKey()
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    try database.withConnection {
      try ClientIdentity.pin("laptop-2", publicKey: key.publicKey, in: $0, at: 0)
    }
  }
  do {
    let migrated = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 1)
    #expect(try tableCount("submitted_jobs", in: migrated) == 1)
  }
  #expect(throws: StorageError.self) {
    try StateDatabase.open(earlier, in: directory.path, at: Fleet.start + 2)
  }
  let snapshots = try Snapshots.list(ClientDatabase.kind, in: directory.path)
  #expect(snapshots.count == 1)
  _ = try Snapshots.restore(earlier, in: directory.path, snapshot: snapshots.first, at: Fleet.start + 3)
  do {
    let restored = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start + 4)
    #expect(try tableCount("submitted_jobs", in: restored) == 0)
    #expect(try ClientIdentity.pinned(in: restored)?.id == "laptop-2")
  }
  let again = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 5)
  #expect(try tableCount("submitted_jobs", in: again) == 1)
  #expect(try ledgerRows(in: again) == 6)
}

/// Client migration 3 adds each record's last running second, with no value until pruning fills it in from the spec,
/// the list of the records it is still to be filled in for, and the index pruning reads: every record is kept. An
/// older client refuses the migrated database as written by a newer engine, and going back is by the snapshot taken
/// before the migration, which holds the same records without them; migrating again from it adds them again.
@Test(.timeLimit(.minutes(1))) func theRunnableUntilMigrationIsUndoneByItsSnapshot() throws {
  let directory = try TemporaryDirectory()
  let earlier = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: ClientDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + RosterStore.migrations
      + Array(ClientDatabase.clientMigrations.prefix(2)))
  let jobID = String(repeating: "ab", count: 32)
  let kept: [String]
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    try database.withConnection { connection throws in
      try ClientIdentity.pin(
        "laptop-2", publicKey: try SoftwareCompositeSigningKey().publicKey, in: connection, at: 0)
      try connection.run(
        "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, x'01', 7)", .text(jobID))
    }
    #expect(try added(in: database) == Added(column: false, unfilled: nil, index: false))
    kept = try clientRows(of: database)
  }
  do {
    let migrated = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 1)
    #expect(try added(in: migrated) == Added(column: true, unfilled: [jobID], index: true))
    #expect(try clientRows(of: migrated) == kept)
    #expect(
      try migrated.withConnection { connection in
        try connection.row("SELECT runnable_until IS NULL FROM submitted_jobs") { try $0.integer(0) }
      } == 1)
  }
  #expect(throws: StorageError.self) {
    try StateDatabase.open(earlier, in: directory.path, at: Fleet.start + 2)
  }
  let snapshots = try Snapshots.list(ClientDatabase.kind, in: directory.path)
  #expect(snapshots.count == 1)
  _ = try Snapshots.restore(earlier, in: directory.path, snapshot: snapshots.first, at: Fleet.start + 3)
  do {
    let restored = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start + 4)
    #expect(try added(in: restored) == Added(column: false, unfilled: nil, index: false))
    #expect(try clientRows(of: restored) == kept)
  }
  let again = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 5)
  #expect(try added(in: again) == Added(column: true, unfilled: [jobID], index: true))
  #expect(try clientRows(of: again) == kept)
  #expect(try ledgerRows(in: again) == 6)
}

/// What client migration 3 adds, as `database` holds it: nil `unfilled` for no such table.
private struct Added: Equatable {
  let column: Bool
  let unfilled: [String]?
  let index: Bool
}

private func added(in database: Database) throws -> Added {
  try database.withConnection { connection in
    let column = try connection.row(
      "SELECT count(*) FROM pragma_table_info('submitted_jobs') WHERE name = 'runnable_until'"
    ) { try $0.integer(0) }
    let hasUnfilled =
      try connection.row(
        "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = 'submitted_jobs_unfilled'"
      ) { try $0.integer(0) } == 1
    let unfilled =
      hasUnfilled
      ? try connection.rows("SELECT job_id FROM submitted_jobs_unfilled ORDER BY job_id") { try $0.text(0) }
      : nil
    let index = try connection.row(
      "SELECT count(*) FROM sqlite_schema WHERE type = 'index' AND name = 'submitted_jobs_by_recorded_at'"
    ) { try $0.integer(0) }
    return Added(column: column == 1, unfilled: unfilled, index: index == 1)
  }
}

@Test(.timeLimit(.minutes(1))) func thePinnedIdentityIsFixed() throws {
  let database = try inMemoryClientDatabase()
  let key = try SoftwareCompositeSigningKey()
  try database.withConnection { try ClientIdentity.pin("laptop-2", publicKey: key.publicKey, in: $0, at: 0) }
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE identity SET identity_id = 'laptop-3'") }, { try $0.run("DELETE FROM identity") },
    { try ClientIdentity.pin("laptop-3", publicKey: key.publicKey, in: $0, at: 0) },
    {
      try $0.run("INSERT INTO identity (slot, identity_id, public_key, pinned_at) VALUES (2, 'x', x'00', 0)")
    },
    // A replace deletes the row without firing the delete trigger, so only the insert guard stops it.
    {
      try $0.run(
        "INSERT OR REPLACE INTO identity (slot, identity_id, public_key, pinned_at) VALUES (1, 'x', x'00', 0)"
      )
    },
    {
      try $0.run(
        "REPLACE INTO identity (slot, identity_id, public_key, pinned_at) VALUES (1, 'laptop-3', ?1, 0)",
        .blob(key.publicKey.rawRepresentation))
    },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try database.withConnection(change) }
  }
  #expect(try ClientIdentity.pinned(in: database)?.id == "laptop-2")
}

/// The stored chain is append-only to a replace too: the chain trigger refuses any roster at or below the newest.
@Test(.timeLimit(.minutes(1))) func theStoredChainCannotBeReplaced() throws {
  let scene = try ClientFleet()
  for version: Int64 in [1, 2] {
    #expect(throws: (any Error).self) {
      try scene.database.withConnection {
        try $0.run(
          "INSERT OR REPLACE INTO rosters SELECT * FROM rosters WHERE version = ?1", .integer(version))
      }
    }
  }
  let stored = try scene.database.withConnection { connection throws in
    try connection.rows("SELECT version, object FROM rosters ORDER BY version") { try $0.blob(1) }
  }
  #expect(stored == [scene.fleet.roster.encoded, scene.roster.encoded])
}

/// Every append-only table refuses a replace on every key, read from the schema and tried on a row seeded in each.
@Test(.timeLimit(.minutes(1))) func everyAppendOnlyClientTableRefusesAReplace() throws {
  let database = try inMemoryClientDatabase()
  try database.withConnection { connection throws in
    try ClientIdentity.pin(
      "laptop-2", publicKey: try SoftwareCompositeSigningKey().publicKey, in: connection, at: 0)
    try connection.execute(
      """
      INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
      VALUES (1, zeroblob(32), NULL, 1, 0, 1, x'00', 0)
      """)
    #expect(try appendOnlyTables(in: connection) == ["identity", "rosters"])
    #expect(try checkReplaceGuards(in: connection) == .passed)
  }
}

/// Roster migration 2 only adds the replace guard: a client database of the release before keeps its identity, its
/// rosters and the job specs it submitted, after a snapshot.
@Test(.timeLimit(.minutes(1))) func theReplaceGuardAppliesToAnExistingClientDatabase() throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let earlier = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: ClientDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1))
      + ClientDatabase.clientMigrations)
  let key = try SoftwareCompositeSigningKey()
  let jobID = String(repeating: "ab", count: 32)
  let kept: [String]
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    try database.withConnection { connection throws in
      try ClientIdentity.pin("laptop-2", publicKey: key.publicKey, in: connection, at: 0)
      try connection.run(
        "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, x'01', 0)", .text(jobID))
    }
    #expect(
      try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
        .adopt(fleet.roster.encoded, onto: nil).adopted)
    kept = try clientRows(of: database)
  }
  let database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(try Snapshots.list(ClientDatabase.kind, in: directory.path).count == 1)
  #expect(try clientRows(of: database) == kept)
  #expect(try database.withConnection { try keysOpenToReplace(in: $0) } == [])
  #expect(try ClientIdentity.pinned(in: database)?.id == "laptop-2")
  #expect(try SubmittedJobs(database: database).spec(of: jobID) == Data([1]))
  #expect(
    try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock).load().chainLength == 1)
}

/// Every row of the identity, the roster chain and the job specs submitted.
private func clientRows(of database: Database) throws -> [String] {
  try database.withConnection { connection throws in
    try connection.rows("SELECT json_array(slot, identity_id, hex(public_key), pinned_at) FROM identity") {
      try $0.text(0)
    }
      + connection.rows("SELECT json_array(version, hex(object)) FROM rosters ORDER BY version") {
        try $0.text(0)
      }
      + connection.rows("SELECT json_array(job_id, hex(job_spec), recorded_at) FROM submitted_jobs") {
        try $0.text(0)
      }
  }
}

/// The identity loads only once pinned, and only with the key pinned beside the id.
@Test(.timeLimit(.minutes(1))) func theIdentityLoadsOnlyWithThePinnedKey() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(throws: NodeIdentityError.notEnrolled) {
    try ClientIdentity.load(stateDirectory: directory.path, database: database)
  }
  let key = try NodeKeyFile.create(at: NodeKeyFile.path(in: directory.path))
  let other = try SoftwareCompositeSigningKey()
  try database.withConnection {
    try ClientIdentity.pin("laptop-2", publicKey: other.publicKey, in: $0, at: 0)
  }
  #expect(throws: NodeIdentityError.keyNotPinned) {
    try ClientIdentity.load(stateDirectory: directory.path, database: database)
  }
  let pinned = try TemporaryDirectory()
  let pinnedDatabase = try StateDatabase.open(ClientDatabase.kind, in: pinned.path, at: Fleet.start)
  let pinnedKey = try NodeKeyFile.create(at: NodeKeyFile.path(in: pinned.path))
  try pinnedDatabase.withConnection {
    try ClientIdentity.pin("laptop-2", publicKey: pinnedKey.publicKey, in: $0, at: 0)
  }
  let identity = try ClientIdentity.load(stateDirectory: pinned.path, database: pinnedDatabase)
  #expect(identity.id == "laptop-2")
  #expect(identity.key.publicKey.rawRepresentation == pinnedKey.publicKey.rawRepresentation)
  #expect(key.publicKey.rawRepresentation != pinnedKey.publicKey.rawRepresentation)
}

func inMemoryClientDatabase() throws -> Database {
  let connection = try Connection.openInMemory()
  let pending = try Migrator.pending(ClientDatabase.kind.migrations, in: connection)
  try Migrator.apply(pending, to: connection, at: Fleet.start)
  return Database(connection)
}

private func ledgerRows(in database: Database) throws -> Int64 {
  try database.withConnection {
    try $0.row("SELECT count(*) FROM schema_migrations") { try $0.integer(0) } ?? 0
  }
}

private func tableCount(_ name: String, in database: Database) throws -> Int64 {
  try database.withConnection {
    try $0.row("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = ?1", [.text(name)]) {
      try $0.integer(0)
    } ?? 0
  }
}
