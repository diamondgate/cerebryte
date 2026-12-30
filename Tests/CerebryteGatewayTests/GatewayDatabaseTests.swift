import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

// The gateway's database: its schema and migrations as shipped, and the node id enrollment pins in it.

@Test(.timeLimit(.minutes(1))) func theGatewaySchemaIsAsShipped() throws {
  let database = try inMemoryGatewayDatabase()
  let schema = try database.withConnection { connection throws in
    try connection.rows(
      "SELECT type || ' ' || name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    ) { try $0.text(0) }
  }
  #expect(
    schema == [
      "index model_requests_by_ended_at", "index model_usage_by_day", "index model_usage_by_month",
      "index model_usage_by_signer_day", "index model_usage_by_started_at",
      "index replay_entries_by_retain_until", "table clock_events",
      "table clock_mark", "table clock_spell", "table model_requests", "table model_usage", "table node",
      "table replay_entries", "table roster_checkpoint", "table rosters", "table schema_migrations",
      "trigger clock_events_no_delete", "trigger clock_events_no_replace", "trigger clock_events_no_update",
      "trigger clock_mark_lowered_only_by_a_reset", "trigger clock_mark_no_delete",
      "trigger clock_mark_no_replace",
      "trigger clock_mark_quarantined_only_by_its_events", "trigger clock_spell_never_lowered",
      "trigger clock_spell_no_replace", "trigger node_no_delete",
      "trigger node_no_replace",
      "trigger node_no_update", "trigger rosters_chain", "trigger rosters_no_delete",
      "trigger rosters_no_replace",
      "trigger rosters_no_update",
    ])
  #expect(
    GatewayDatabase.kind.migrations.map { "\($0.component) \($0.version)" } == [
      "replay 1", "clock 1", "clock 2", "clock 3", "roster 1", "roster 2", "gateway 1", "gateway 2",
      "gateway 3", "gateway 4",
    ])
  #expect(GatewayDatabase.applicationID == 0x4342_4757)
}

/// A shipped migration is never edited; the checksums recorded in every gateway database must stay these.
@Test(.timeLimit(.minutes(1))) func theGatewayMigrationIsAsShipped() throws {
  let database = try inMemoryGatewayDatabase()
  let checksums = try database.withConnection { connection throws in
    try connection.rows(
      "SELECT version, lower(hex(checksum)) FROM schema_migrations WHERE component = 'gateway' ORDER BY version"
    ) { "\(try $0.integer(0)) \(try $0.text(1))" }
  }
  #expect(checksums == pinnedGatewayChecksums.enumerated().map { "\($0.offset + 1) \($0.element)" })
}

/// Recorded when each migration shipped.
private let pinnedGatewayChecksums = [
  "2273974f43f87863d4f0da7a04d281d90ed3e3b50ec2823eee46fe9bb004acd5",
  "60d209235286b0167bba51fc4c13fed810caab88572793547d0499a4a6bee30b",
  "a4b3801a2a4b66a37a3fc7af31e1b14b93f364d6704a88d4800dc5d07b1fd81d",
  "e3462a481a206671aaeb6a78cad255b114a84b8b23b353896564ffc1a16d35fc",
]

/// A database opened again applies nothing, and a database of another kind under the gateway's name is not opened.
@Test(.timeLimit(.minutes(1))) func theGatewayDatabaseOpensOnlyAsItself() throws {
  let directory = try TemporaryDirectory()
  _ = try StateDatabase.open(GatewayDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(try directory.mode(of: directory.file("gateway.sqlite")) == 0o600)
  _ = try StateDatabase.open(GatewayDatabase.kind, in: directory.path, at: Fleet.start + 5)
  #expect(try Snapshots.list(GatewayDatabase.kind, in: directory.path).isEmpty)
  let impostor = DatabaseKind(
    name: "gateway", applicationID: 0x4342_574B, migrations: GatewayDatabase.kind.migrations)
  #expect(throws: StorageError.foreignDatabase) {
    try StateDatabase.open(impostor, in: directory.path, at: Fleet.start)
  }
}

@Test(.timeLimit(.minutes(1))) func thePinnedNodeIDIsFixed() throws {
  let database = try inMemoryGatewayDatabase()
  let key = try SoftwareCompositeSigningKey()
  try database.withConnection {
    try GatewayIdentity.pin("gateway-1", publicKey: key.publicKey, in: $0, at: 0)
  }
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE node SET node_id = 'gateway-2'") }, { try $0.run("DELETE FROM node") },
    { try GatewayIdentity.pin("gateway-2", publicKey: key.publicKey, in: $0, at: 0) },
    { try $0.run("INSERT INTO node (slot, node_id, public_key, pinned_at) VALUES (2, 'x', x'00', 0)") },
    {
      try $0.run(
        "INSERT OR REPLACE INTO node (slot, node_id, public_key, pinned_at) VALUES (1, 'x', x'00', 0)")
    },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try database.withConnection(change) }
  }
  #expect(try GatewayIdentity.pinnedNode(in: database)?.nodeID == "gateway-1")
}

/// Every append-only table refuses a replace on every key, read from the schema and tried on a row seeded in each.
@Test(.timeLimit(.minutes(1))) func everyAppendOnlyGatewayTableRefusesAReplace() throws {
  let database = try inMemoryGatewayDatabase()
  try database.withConnection { connection throws in
    try GatewayIdentity.pin(
      "gateway-1", publicKey: try SoftwareCompositeSigningKey().publicKey, in: connection, at: 0)
    try connection.execute(
      """
      INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
      VALUES (1, zeroblob(32), NULL, 1, 0, 1, x'00', 0);
      INSERT INTO clock_events (at, event, high_water, to_state) VALUES (0, 'started', 0, 'ok');
      INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, changes,
        exhausted_readings)
      VALUES (1, 1, 'ok', 0, 0, 'ok', 'unconfirmed', 1, 1);
      """)
    #expect(try appendOnlyTables(in: connection) == ["clock_events", "clock_mark", "node", "rosters"])
    #expect(
      try guardedTables(in: connection) == ["clock_events", "clock_mark", "clock_spell", "node", "rosters"])
    #expect(try checkReplaceGuards(in: connection) == .passed)
  }
}

func inMemoryGatewayDatabase() throws -> Database {
  let connection = try Connection.openInMemory()
  let pending = try Migrator.pending(GatewayDatabase.kind.migrations, in: connection)
  try Migrator.apply(pending, to: connection, at: Fleet.start)
  return Database(connection)
}
