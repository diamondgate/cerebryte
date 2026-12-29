import CerebryteJobs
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
      "index attempts_by_node", "index attempts_one_live_per_job", "index clock_resets_by_node",
      "index development_key_acceptances_by_time", "index enrollment_requests_by_receipt",
      "index job_recipients_by_node", "index jobs_by_state",
      "index jobs_by_submission",
      "index jobs_by_submitter", "index replay_entries_by_retain_until",
      "table attempts", "table clock_events", "table clock_mark", "table clock_reset_reports",
      "table clock_resets", "table clock_spell", "table coordinator_identity",
      "table development_key_acceptances",
      "table enrollment_prekey",
      "table enrollment_requests", "table enrollment_tokens", "table job_events", "table job_recipients",
      "table job_refusals", "table jobs", "table node_events", "table node_prekeys",
      "table node_request_floors",
      "table node_request_high_water", "table nodes", "table relay_admission", "table replay_entries",
      "table roster_checkpoint",
      "table rosters", "table scheduling_policy_events", "table scheduling_tunings",
      "table schema_migrations",
      "trigger attempts_ended_are_final", "trigger attempts_no_replace",
      "trigger attempts_no_replacing_update",
      "trigger clock_events_no_delete", "trigger clock_events_no_replace",
      "trigger clock_events_no_update", "trigger clock_mark_lowered_only_by_a_reset",
      "trigger clock_mark_no_delete", "trigger clock_mark_no_replace",
      "trigger clock_mark_quarantined_only_by_its_events", "trigger clock_reset_reports_no_delete",
      "trigger clock_reset_reports_no_replace", "trigger clock_reset_reports_no_update",
      "trigger clock_resets_no_delete", "trigger clock_resets_no_replace", "trigger clock_resets_no_update",
      "trigger clock_spell_never_lowered", "trigger clock_spell_no_replace",
      "trigger coordinator_identity_no_delete",
      "trigger coordinator_identity_no_replace", "trigger coordinator_identity_no_update",
      "trigger development_key_acceptances_kept_14_days",
      "trigger development_key_acceptances_no_replace",
      "trigger development_key_acceptances_no_update", "trigger enrollment_requests_keep_their_envelope",
      "trigger enrollment_requests_no_replace", "trigger enrollment_requests_no_replacing_update",
      "trigger job_events_no_delete", "trigger job_events_no_replace",
      "trigger job_events_no_update", "trigger job_recipients_no_replace", "trigger job_recipients_no_update",
      "trigger jobs_no_replace", "trigger jobs_no_replacing_update", "trigger jobs_terminal_states_are_final",
      "trigger node_events_no_delete", "trigger node_events_no_replace",
      "trigger node_events_no_update", "trigger node_request_floors_no_delete",
      "trigger node_request_floors_no_replace", "trigger node_request_floors_no_update",
      "trigger node_request_high_water_never_lowered", "trigger node_request_high_water_no_delete",
      "trigger node_request_high_water_no_replace", "trigger rosters_chain", "trigger rosters_no_delete",
      "trigger rosters_no_replace",
      "trigger rosters_no_update", "trigger scheduling_policy_events_no_delete",
      "trigger scheduling_policy_events_no_replace",
      "trigger scheduling_policy_events_no_update", "trigger scheduling_tunings_chain",
      "trigger scheduling_tunings_no_delete", "trigger scheduling_tunings_no_replace",
      "trigger scheduling_tunings_no_update",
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
      "1 1ef50d2c7b559e0c7488cfa2c199eda72d0834de015124c9c16cc67aab55979a",
      "2 8eb59fdf4630b7405887e92f952c7d810f44eedfbafe79e96f572a5d130c7e08",
      "3 c9e1d4318eccd38daff1577580cc1d9f32ae6d30240ef0121e5d0a5ca6a698fb",
      "4 e584f497d6d0f6434c8f4521244e75a8484a9a2ff05121bb122b97f4e9405d27",
      "5 1a6543515377d9e9257cf3c660a383ce434412eafa8e44475d79c80eeae8f74e",
      "6 3a963a67a2320b4f599c730855d2b4a0cbdf78ecc3807ba13a522ad0d6dbb9af",
      "7 cfff2ad3df53455bc1af8cbc0d842566de0ed950fdf5db45dc9ae284969e3048",
      "8 4d8536c62650db3df9e10654eebe4cc4327c6b614b55f1e1c91e5501e554c35b",
      "9 ae29fcc3de3e512e5d167d1e00e3057421fb5732c6501760a235ee253e4ff3d7",
      "10 4d6b18a6b3a1dba480be3e17c170894ac7af47211c06271b4673e7d067fcfdad",
      "11 ab580c0f8cf41ea43e0c5950c43442b01262ab27edaea04e9e51f27ff083ba23",
      "12 436c1e5e99cd88e864618f514bbba9d3fb5ed4281f8d927d77296a750325154d",
    ])
}

/// The clock guard's first migration is the one shipped with it, applied right after the replay store's, before
/// every other component's, so the mark it seeds is never a time the same upgrade wrote; its second follows it.
@Test(.timeLimit(.minutes(1))) func theCoordinatorClockMigrationIsAsShipped() throws {
  let database = try inMemoryCoordinatorDatabase()
  let checksum = try database.withConnection { connection in
    try connection.row(
      "SELECT lower(hex(checksum)) FROM schema_migrations WHERE component = 'clock' AND version = 1"
    ) {
      try $0.text(0)
    }
  }
  #expect(checksum == "c281e0973945c4c132ad095dc45e23220278443ce19998a150b526ae2e263757")
  #expect(
    CoordinatorDatabase.kind.migrations.map(\.component).drop { $0 == "replay" }.first == "clock")
  #expect(CoordinatorDatabase.kind.migrations.filter { $0.component == "clock" }.map(\.version) == [1, 2, 3])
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

/// The tuning tables are added to a database holding jobs and attempts, after a snapshot; the queue then carries
/// on with them, and reopening applies nothing more.
@Test(.timeLimit(.minutes(1))) func theTuningMigrationAppliesToAnExistingQueueDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let secondRelease = DatabaseKind(
    name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + CoordinatorDatabase.queueMigrations.prefix(2))
  // The queue data of a second-release database: written by this engine, then what every later migration added
  // and their ledger entries taken out. Each only adds, so what is left is exactly that release's schema.
  let running: JobRecord
  let queued: JobRecord
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    guard case .created(let first) = try await queue.submit(try fleet.jobSpec()) else {
      throw HarnessError.notCreated
    }
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    guard case .offer = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
    running = try await queue.start(try fleet.start(first.jobID, attempt: 1), jobID: first.jobID, attempt: 1)
    guard case .created(let second) = try await queue.submit(try fleet.jobSpec()) else {
      throw HarnessError.notCreated
    }
    queued = second
    try database.withConnection { connection in
      try connection.execute(
        """
        DROP TABLE scheduling_policy_events; DROP TABLE scheduling_tunings;
        DROP TABLE roster_checkpoint; DROP TABLE rosters; DROP TABLE job_recipients; DROP TABLE node_prekeys;
        DROP TABLE enrollment_prekey; DROP TABLE enrollment_tokens; DROP TABLE enrollment_requests;
        DROP TABLE coordinator_identity; DROP TRIGGER job_events_no_replace; DROP TRIGGER node_events_no_replace;
        DROP TRIGGER development_key_acceptances_no_replace; DROP TABLE clock_events; DROP TABLE clock_mark; DROP TABLE clock_spell;
        ALTER TABLE attempts DROP COLUMN refused_seconds; DROP TABLE clock_reset_reports; DROP TABLE clock_resets;
        DROP TABLE node_request_floors; DROP TABLE node_request_high_water; DROP TRIGGER jobs_no_replace;
        DROP TRIGGER jobs_no_replacing_update; DROP TRIGGER attempts_no_replace;
        DROP TRIGGER attempts_no_replacing_update; DROP TABLE relay_admission
        """)
      try connection.run(
        """
        DELETE FROM schema_migrations
        WHERE (component = 'queue' AND version >= 3) OR component IN ('roster', 'clock', 'request_floor')
        """)
    }
  }
  // The reconstruction is exactly what that release creates.
  let reconstructed = try schema(
    of: StateDatabase.open(secondRelease, in: directory.path, at: Fleet.start + 5))
  let release = try TemporaryDirectory()
  #expect(
    reconstructed == (try schema(of: StateDatabase.open(secondRelease, in: release.path, at: Fleet.start))))
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).isEmpty)

  for reopening in 0..<2 {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10 + Int64(reopening))
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    #expect(try await queue.schedulingState(for: Fleet.laptop).tuning == nil)
    // The first policy after the upgrade is the baseline, and reopening logs nothing more.
    #expect(
      try database.withConnection { connection in
        try connection.rows("SELECT reason FROM scheduling_policy_events") { try $0.text(0) }
      } == ["baseline"])
    if reopening == 0 {
      #expect(try await queue.job(running.jobID, for: Fleet.laptop) == running)
      #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
      // The queue carries on: the running attempt reports. The queued job names no recipients, as no job of that
      // release did, so it is never offered and waits until its spec expires.
      let reported = try await queue.report(
        try fleet.result(running.jobID, attempt: 1, outcome: .succeeded), jobID: running.jobID, attempt: 1)
      #expect(reported.state == .succeeded)
      if case .offer = try await queue.claim(try fleet.claim()) {
        Issue.record("a job without recipients was offered")
      }
    } else {
      #expect(try await queue.job(running.jobID, for: Fleet.laptop).state == .succeeded)
      #expect(try await queue.job(queued.jobID, for: Fleet.laptop).state == .queued)
    }
  }
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// Every schema object and its SQL, and the migrations recorded, without their times.
private func schema(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT type, name, coalesce(sql, '') FROM sqlite_schema ORDER BY type, name") {
      "\(try $0.text(0)) \(try $0.text(1)) \(try $0.text(2))"
    }
      + connection.rows(
        "SELECT component, version, lower(hex(checksum)) FROM schema_migrations ORDER BY component, version"
      ) { "\(try $0.text(0)) \(try $0.integer(1)) \(try $0.text(2))" }
  }
}

/// A third-release coordinator database gains the roster tables and every later queue table, after a snapshot,
/// with its queue untouched; the queue carries on, and the first roster published is stored.
@Test(.timeLimit(.minutes(1))) func theRosterMigrationAppliesToAnExistingCoordinatorDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let thirdRelease = DatabaseKind(
    name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + CoordinatorDatabase.queueMigrations.prefix(3))
  let queued: JobRecord
  do {
    let database = try StateDatabase.open(thirdRelease, in: directory.path, at: Fleet.start)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    let jobID = try queueAsBeforeSealing(try fleet.jobSpec(), in: database, at: Fleet.start)
    queued = try await queue.job(jobID, for: Fleet.laptop)
  }
  let before = try schema(of: StateDatabase.open(thirdRelease, in: directory.path, at: Fleet.start + 5))
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
  let after = try schema(of: database)
  let named = { (rows: [String]) in rows.map { $0.split(separator: " ").prefix(2).joined(separator: " ") } }
  // Queue 8 adds a column to `attempts`: its definition is the one that changes.
  #expect(named(before.filter { !after.contains($0) }) == ["table attempts"])
  #expect(
    named(after.filter { !before.contains($0) })
      == [
        "index clock_resets_by_node", "index enrollment_requests_by_receipt", "index job_recipients_by_node",
        "index sqlite_autoindex_enrollment_requests_1", "index sqlite_autoindex_enrollment_requests_2",
        "index sqlite_autoindex_enrollment_tokens_1", "index sqlite_autoindex_node_prekeys_1",
        "index sqlite_autoindex_rosters_1", "table attempts", "table clock_events", "table clock_mark",
        "table clock_reset_reports", "table clock_resets", "table clock_spell", "table coordinator_identity",
        "table enrollment_prekey",
        "table enrollment_requests", "table enrollment_tokens", "table job_recipients", "table node_prekeys",
        "table node_request_floors", "table node_request_high_water", "table relay_admission",
        "table roster_checkpoint", "table rosters", "trigger attempts_no_replace",
        "trigger attempts_no_replacing_update", "trigger clock_events_no_delete",
        "trigger clock_events_no_replace", "trigger clock_events_no_update",
        "trigger clock_mark_lowered_only_by_a_reset", "trigger clock_mark_no_delete",
        "trigger clock_mark_no_replace", "trigger clock_mark_quarantined_only_by_its_events",
        "trigger clock_reset_reports_no_delete", "trigger clock_reset_reports_no_replace",
        "trigger clock_reset_reports_no_update", "trigger clock_resets_no_delete",
        "trigger clock_resets_no_replace", "trigger clock_resets_no_update",
        "trigger clock_spell_never_lowered",
        "trigger clock_spell_no_replace",
        "trigger coordinator_identity_no_delete",
        "trigger coordinator_identity_no_replace", "trigger coordinator_identity_no_update",
        "trigger development_key_acceptances_no_replace",
        "trigger enrollment_requests_keep_their_envelope", "trigger enrollment_requests_no_replace",
        "trigger enrollment_requests_no_replacing_update", "trigger job_events_no_replace",
        "trigger job_recipients_no_replace", "trigger job_recipients_no_update", "trigger jobs_no_replace",
        "trigger jobs_no_replacing_update", "trigger node_events_no_replace",
        "trigger node_request_floors_no_delete", "trigger node_request_floors_no_replace",
        "trigger node_request_floors_no_update", "trigger node_request_high_water_never_lowered",
        "trigger node_request_high_water_no_delete", "trigger node_request_high_water_no_replace",
        "trigger rosters_chain", "trigger rosters_no_delete", "trigger rosters_no_replace",
        "trigger rosters_no_update", "trigger scheduling_policy_events_no_replace",
        "trigger scheduling_tunings_no_replace", "clock 1", "clock 2", "clock 3", "queue 4",
        "queue 5", "queue 6", "queue 7", "queue 8", "queue 9", "queue 10", "queue 11", "queue 12",
        "request_floor 1",
        "roster 1", "roster 2",
      ])
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests())
  #expect(try await queue.job(queued.jobID, for: Fleet.laptop) == queued)
  let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  #expect(try store.load().held == nil)
  #expect(try store.adopt(fleet.roster.encoded, onto: nil).adopted)
  #expect(try store.load().held?.head.rosterVersion == 1)
  #expect(
    try database.withConnection { try Migrator.pending(CoordinatorDatabase.kind.migrations, in: $0) }.isEmpty)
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
