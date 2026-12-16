import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

@Test(.timeLimit(.minutes(1))) func theCoordinatorSchemaIsAsShipped() throws {
  let database = try inMemoryCoordinatorDatabase()
  let schema = try database.withConnection { connection in
    try connection.rows(
      "SELECT type || ' ' || name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    ) { try $0.text(0) }
  }
  #expect(
    schema == [
      "index attempts_by_node", "index attempts_one_live_per_job",
      "index development_key_acceptances_by_time",
      "index jobs_by_state",
      "index jobs_by_submission",
      "index jobs_by_submitter", "index replay_entries_by_retain_until",
      "table attempts", "table development_key_acceptances", "table job_events", "table job_refusals",
      "table jobs", "table node_events", "table nodes", "table replay_entries", "table schema_migrations",
      "trigger attempts_ended_are_final", "trigger development_key_acceptances_kept_14_days",
      "trigger development_key_acceptances_no_update", "trigger job_events_no_delete",
      "trigger job_events_no_update", "trigger jobs_terminal_states_are_final",
      "trigger node_events_no_delete",
      "trigger node_events_no_update",
    ])
}

@Test(.timeLimit(.minutes(1))) func theNodeAndDevelopmentKeyLogsAreAppendOnly() async throws {
  let harness = try Harness()
  let theirs = try await harness.running(on: Fleet.otherMac)
  try await harness.heartbeat(
    Fleet.mac, running: [AttemptReference(jobID: theirs.jobID, attempt: theirs.attempt)])
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 1)
  #expect(try harness.scalar("SELECT count(*) FROM development_key_acceptances") > 0)
  // Rows here carry the test clock's time, but the 14-day rule reads SQLite's own clock; a row written at host
  // time keeps the delete refused whatever the date.
  try harness.database.withConnection {
    try $0.run(
      "INSERT INTO development_key_acceptances (signer, unique_id, object_type, at) VALUES ('x', ?1, 'heartbeat', ?2)",
      [.blob(Data(repeating: 1, count: 16)), .integer(hostNow())])
  }
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE node_events SET at = 0") }, { try $0.run("DELETE FROM node_events") },
    { try $0.run("UPDATE development_key_acceptances SET at = 0") },
    { try $0.run("DELETE FROM development_key_acceptances") },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
}

@Test(.timeLimit(.minutes(1))) func anEndedAttemptChangesOnlyToTakeALateResultWhenLost() async throws {
  let harness = try Harness()
  _ = try await harness.running()
  try await harness.sweep(after: 181)
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE attempts SET state = 'running'") },
    { try $0.run("UPDATE attempts SET result_object = x'00', ended_at = 1") },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
  try harness.database.withConnection { try $0.run("UPDATE attempts SET result_object = x'00'") }
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("UPDATE attempts SET result_object = x'01'") }
  }
}

/// Seconds since the epoch by the host's clock, which SQLite's own `'now'` also reads.
private func hostNow() -> Int64 { Int64(Date().timeIntervalSince1970) }

private let fourteenDays: Int64 = 14 * 86_400

@Test(.timeLimit(.minutes(1))) func developmentKeyAcceptancesAreKeptFourteenDaysThenPruned() async throws {
  let harness = try Harness()
  let now = hostNow()
  try harness.database.withConnection { connection in
    for (uniqueID, at) in [(UInt8(1), now - fourteenDays - 3_600), (2, now - fourteenDays + 3_600)] {
      try connection.run(
        "INSERT INTO development_key_acceptances (signer, unique_id, object_type, at) VALUES ('x', ?1, 'heartbeat', ?2)",
        [.blob(Data(repeating: uniqueID, count: 16)), .integer(at)])
    }
  }
  // Within the 14 days nothing may delete it, the coordinator included.
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("DELETE FROM development_key_acceptances") }
  }
  try await harness.queue.sweep()
  #expect(
    try harness.scalar(
      "SELECT count(*) FROM development_key_acceptances WHERE at < ?1", [.integer(now - fourteenDays)])
      == 0)
  #expect(try harness.scalar("SELECT count(*) FROM development_key_acceptances") == 1)
}

@Test(.timeLimit(.minutes(1))) func theRetentionMigrationAppliesToAnExistingQueueDatabase() throws {
  let directory = try TemporaryDirectory()
  let firstRelease = DatabaseKind(
    name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + CoordinatorDatabase.queueMigrations.prefix(1))
  do {
    let database = try StateDatabase.open(firstRelease, in: directory.path, at: Fleet.start)
    try database.withConnection {
      try $0.run(
        "INSERT INTO development_key_acceptances (signer, unique_id, object_type, at) VALUES ('x', ?1, 'heartbeat', 1)",
        [.blob(Data(count: 16))])
    }
  }
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
  try database.withConnection { try $0.run("DELETE FROM development_key_acceptances WHERE at < 2") }
  #expect(
    try database.withConnection {
      try $0.row("SELECT count(*) FROM development_key_acceptances") { try $0.integer(0) }
    } == 0)
}
