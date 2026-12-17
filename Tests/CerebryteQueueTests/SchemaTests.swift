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
      "table jobs", "table node_events", "table nodes", "table replay_entries",
      "table scheduling_policy_events", "table scheduling_tunings", "table schema_migrations",
      "trigger attempts_ended_are_final", "trigger development_key_acceptances_kept_14_days",
      "trigger development_key_acceptances_no_update", "trigger job_events_no_delete",
      "trigger job_events_no_update", "trigger jobs_terminal_states_are_final",
      "trigger node_events_no_delete",
      "trigger node_events_no_update", "trigger scheduling_policy_events_no_delete",
      "trigger scheduling_policy_events_no_update", "trigger scheduling_tunings_chain",
      "trigger scheduling_tunings_no_delete", "trigger scheduling_tunings_no_update",
    ])
}

/// A shipped migration is never edited; the checksums recorded in every database must stay these.
@Test(.timeLimit(.minutes(1))) func theQueueMigrationsAreAsShipped() throws {
  let database = try inMemoryCoordinatorDatabase()
  let checksums = try database.withConnection { connection in
    try connection.rows(
      "SELECT version, lower(hex(checksum)) FROM schema_migrations WHERE component = 'queue' ORDER BY version"
    ) { "\(try $0.integer(0)) \(try $0.text(1))" }
  }
  #expect(
    checksums == [
      "1 98ae11560d26dcf42cc4b51b41ba505f29b496f1545a45188c79a7c4b8e37387",
      "2 8eb59fdf4630b7405887e92f952c7d810f44eedfbafe79e96f572a5d130c7e08",
      "3 e484b46938fa48a6e514f1cef4a1254825f94544877f536e5846f0bd7c2baca8",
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

/// The tuning tables are added to a database holding queue data, after a snapshot, and reopening applies
/// nothing more.
@Test(.timeLimit(.minutes(1))) func theTuningMigrationAppliesToAnExistingQueueDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let secondRelease = DatabaseKind(
    name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + CoordinatorDatabase.queueMigrations.prefix(2))
  do {
    let database = try StateDatabase.open(secondRelease, in: directory.path, at: Fleet.start)
    try database.withConnection {
      try $0.run(
        "INSERT INTO development_key_acceptances (signer, unique_id, object_type, at) VALUES ('x', ?1, 'heartbeat', ?2)",
        [.blob(Data(count: 16)), .integer(hostNow())])
    }
  }
  for reopening in 0..<2 {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10 + Int64(reopening))
    #expect(
      try database.withConnection {
        try $0.row("SELECT count(*) FROM development_key_acceptances") { try $0.integer(0) }
      } == 1)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
    #expect(try await queue.schedulingState(for: Fleet.laptop).tuning == nil)
  }
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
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
