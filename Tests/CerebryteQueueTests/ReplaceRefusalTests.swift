import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Each append-only table refuses a replace as it refuses an update or a delete (queue migration 7, roster migration
// 2): a replace deletes the row it conflicts with without firing the delete trigger. Both migrations only add
// triggers, so a database of the release before carries on with every row; going back is a restore of the snapshot
// taken before them.

/// What queue migration 7 and roster migration 2 add, as `objects(of:)` lists it.
let addedByReplaceRefusal = [
  "trigger development_key_acceptances_no_replace", "trigger job_events_no_replace",
  "trigger node_events_no_replace", "trigger rosters_no_replace",
  "trigger scheduling_policy_events_no_replace",
  "trigger scheduling_tunings_no_replace", "queue 7", "roster 2",
]

/// Every guarded table refuses a replace on every key, and one that allows some updates an update onto another row's
/// key, read from the schema and tried on rows of each: the queue's tables as the queue writes them, with a second
/// job running so an update can be tried, and a pinned identity, a stored roster and enrollment requests seeded as
/// rows.
@Test(.timeLimit(.minutes(1))) func everyGuardedCoordinatorTableRefusesAReplace() async throws {
  let harness = try await filledHarness()
  _ = try await harness.running(on: Fleet.mac)
  try harness.database.withConnection { connection throws in
    try connection.execute(
      """
      INSERT INTO enrollment_requests (request_id, token_id, envelope, received_at, expires_at)
      VALUES (zeroblob(16), zeroblob(16), x'00', 0, 300), (randomblob(16), randomblob(16), x'00', 0, 300)
      """)
    try connection.execute(
      """
      INSERT INTO coordinator_identity (slot, node_id, public_key, request_id, pinned_at)
      VALUES (1, 'coordinator-1', x'00', zeroblob(16), 0);
      INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
      VALUES (1, zeroblob(32), NULL, 1, 0, 1, x'00', 0);
      INSERT INTO clock_events (at, event, high_water, to_state) VALUES (0, 'started', 0, 'ok');
      INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, changes,
        exhausted_readings)
      VALUES (1, 1, 'ok', 0, 0, 'ok', 'unconfirmed', 1, 1);
      INSERT INTO clock_resets (content_hash, node_id, replaces_high_water, issued_at, expires_at, object,
        received_at)
      VALUES (zeroblob(32), 'mac-1', 1, 0, 300, x'00', 0);
      INSERT INTO clock_reset_reports (content_hash, reported_high_water, heartbeat_issued_at, received_at)
      VALUES (zeroblob(32), 0, 0, 0);
      INSERT INTO node_request_floors (node_id, reset_hash, issued_at) VALUES ('mac-1', zeroblob(32), 0)
      """)
    #expect(
      try appendOnlyTables(in: connection) == [
        "clock_events", "clock_mark", "clock_reset_reports", "clock_resets", "coordinator_identity",
        "development_key_acceptances", "job_events",
        "node_events", "node_request_floors", "node_request_high_water", "rosters",
        "scheduling_policy_events", "scheduling_tunings",
      ])
    #expect(
      try guardedTables(in: connection) == [
        "attempts", "clock_events", "clock_mark", "clock_reset_reports", "clock_resets", "clock_spell",
        "coordinator_identity",
        "development_key_acceptances", "enrollment_requests", "job_events", "job_recipients", "jobs",
        "node_events", "node_request_floors", "node_request_high_water", "rosters",
        "scheduling_policy_events", "scheduling_tunings",
      ])
    let check = try checkReplaceGuards(in: connection)
    #expect(check.openKeys == [])
    #expect(check.replacedKeys == [])
    #expect(
      check.unchecked == [
        "attempts: unique index attempts_one_live_per_job is partial; check by hand that a replace on it is refused"
      ])
  }
}

/// A queue with a row in each of its append-only tables: a job's history, a node event, development-key
/// acceptances, a tuning and the policy events.
private func filledHarness() async throws -> Harness {
  let harness = try Harness()
  let theirs = try await harness.running(on: Fleet.otherMac)
  try await harness.heartbeat(
    Fleet.mac, running: [AttemptReference(jobID: theirs.jobID, attempt: theirs.attempt)])
  try harness.bound()
  try await harness.tune { $0.offerTimeoutSeconds = 90 }
  return harness
}

private let jobEvents: StaticString = """
  SELECT json_array(hex(job_id), sequence, at, from_state, to_state, attempt, node_id, reason) FROM job_events
  ORDER BY job_id, sequence
  """

@Test(.timeLimit(.minutes(1))) func theJobHistoryRefusesAReplace() async throws {
  let harness = try await filledHarness()
  let replaces: [StaticString] = [
    """
    INSERT OR REPLACE INTO job_events (job_id, sequence, at, to_state, reason)
    SELECT job_id, sequence, 0, 'failed', 'replaced' FROM job_events LIMIT 1
    """,
    """
    REPLACE INTO job_events (job_id, sequence, at, to_state, reason)
    SELECT job_id, sequence, 0, 'failed', 'replaced' FROM job_events LIMIT 1
    """,
  ]
  for replace in replaces {
    #expect(
      try outcome(of: replace, in: harness.database, rows: jobEvents) == .refused("job_events is append-only")
    )
  }
  let count = try harness.scalar("SELECT count(*) FROM job_events")
  try harness.database.withConnection {
    try $0.run(
      """
      INSERT INTO job_events (job_id, sequence, at, to_state, reason)
      SELECT job_id, max(sequence) + 1, 0, 'failed', 'appended' FROM job_events GROUP BY job_id LIMIT 1
      """)
  }
  #expect(try harness.scalar("SELECT count(*) FROM job_events") == count + 1)
}

private let nodeEvents: StaticString = """
  SELECT json_array(node_id, hex(job_id), attempt, reason, at) FROM node_events
  ORDER BY node_id, job_id, attempt, reason
  """

/// A node event is logged once: the same fence again is not an error and logs nothing more.
@Test(.timeLimit(.minutes(1))) func theNodeEventLogRefusesAReplace() async throws {
  let harness = try await filledHarness()
  let replaces: [StaticString] = [
    """
    INSERT OR REPLACE INTO node_events (node_id, job_id, attempt, reason, at)
    SELECT node_id, job_id, attempt, reason, 0 FROM node_events LIMIT 1
    """,
    """
    REPLACE INTO node_events (node_id, job_id, attempt, reason, at)
    SELECT node_id, job_id, attempt, reason, 0 FROM node_events LIMIT 1
    """,
  ]
  for replace in replaces {
    #expect(
      try outcome(of: replace, in: harness.database, rows: nodeEvents)
        == .refused("node_events is append-only"))
  }
  let theirs = try #require(
    try harness.database.withConnection {
      try $0.row("SELECT lower(hex(job_id)), attempt FROM node_events") {
        AttemptReference(jobID: try $0.text(0), attempt: try $0.integer(1))
      }
    })
  try await harness.heartbeat(Fleet.mac, running: [theirs])
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 1)
  try harness.database.withConnection {
    try $0.run(
      """
      INSERT INTO node_events (node_id, job_id, attempt, reason, at)
      SELECT node_id, job_id, attempt + 1, reason, 0 FROM node_events LIMIT 1
      """)
  }
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 2)
}

private let developmentKeyAcceptances: StaticString = """
  SELECT json_array(signer, hex(unique_id), object_type, at) FROM development_key_acceptances
  ORDER BY signer, unique_id
  """

@Test(.timeLimit(.minutes(1))) func theDevelopmentKeyLogRefusesAReplace() async throws {
  let harness = try await filledHarness()
  let replaces: [StaticString] = [
    """
    INSERT OR REPLACE INTO development_key_acceptances (signer, unique_id, object_type, at)
    SELECT signer, unique_id, 'replaced', 0 FROM development_key_acceptances LIMIT 1
    """,
    """
    REPLACE INTO development_key_acceptances (signer, unique_id, object_type, at)
    SELECT signer, unique_id, 'replaced', 0 FROM development_key_acceptances LIMIT 1
    """,
  ]
  for replace in replaces {
    #expect(
      try outcome(of: replace, in: harness.database, rows: developmentKeyAcceptances)
        == .refused("development_key_acceptances is append-only"))
  }
  let count = try harness.scalar("SELECT count(*) FROM development_key_acceptances")
  try harness.database.withConnection {
    try $0.run(
      """
      INSERT INTO development_key_acceptances (signer, unique_id, object_type, at)
      VALUES ('appended', zeroblob(16), 'heartbeat', 0)
      """)
  }
  #expect(try harness.scalar("SELECT count(*) FROM development_key_acceptances") == count + 1)
}

private let schedulingTunings: StaticString = """
  SELECT json_array(sequence, hex(content_hash), hex(previous_hash), signer, hex(unique_id), roster_version,
    hex(object), applied_at)
  FROM scheduling_tunings ORDER BY sequence
  """

/// A replace naming the current tuning as its previous one passes the chain, so only the replace guard stops it, on
/// either key: the sequence, or the content hash under a new sequence.
@Test(.timeLimit(.minutes(1))) func theTuningLogRefusesAReplace() async throws {
  let harness = try await filledHarness()
  let replaces: [StaticString] = [
    """
    INSERT OR REPLACE INTO scheduling_tunings
      (sequence, content_hash, previous_hash, signer, unique_id, roster_version, object, applied_at)
    SELECT sequence, randomblob(32), content_hash, signer, unique_id, roster_version, object, 0
    FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1
    """,
    """
    REPLACE INTO scheduling_tunings
      (sequence, content_hash, previous_hash, signer, unique_id, roster_version, object, applied_at)
    SELECT sequence, randomblob(32), content_hash, signer, unique_id, roster_version, object, 0
    FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1
    """,
    """
    INSERT OR REPLACE INTO scheduling_tunings
      (content_hash, previous_hash, signer, unique_id, roster_version, object, applied_at)
    SELECT content_hash, content_hash, signer, unique_id, roster_version, object, 0
    FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1
    """,
    """
    REPLACE INTO scheduling_tunings
      (content_hash, previous_hash, signer, unique_id, roster_version, object, applied_at)
    SELECT content_hash, content_hash, signer, unique_id, roster_version, object, 0
    FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1
    """,
  ]
  for replace in replaces {
    #expect(
      try outcome(of: replace, in: harness.database, rows: schedulingTunings)
        == .refused("scheduling_tunings is append-only"))
  }
  try harness.database.withConnection {
    try $0.run(
      """
      INSERT INTO scheduling_tunings
        (content_hash, previous_hash, signer, unique_id, roster_version, object, applied_at)
      SELECT randomblob(32), content_hash, signer, unique_id, roster_version, object, 0
      FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1
      """)
  }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 2)
}

private let policyEvents: StaticString = """
  SELECT json_array(sequence, at, reason, roster_version, hex(tuning_hash), setting, old_value, new_value,
    effective, bounds)
  FROM scheduling_policy_events ORDER BY sequence
  """

@Test(.timeLimit(.minutes(1))) func thePolicyEventLogRefusesAReplace() async throws {
  let harness = try await filledHarness()
  let replaces: [StaticString] = [
    """
    INSERT OR REPLACE INTO scheduling_policy_events (sequence, at, reason, roster_version, effective)
    SELECT sequence, 0, 'baseline', roster_version, 'replaced' FROM scheduling_policy_events LIMIT 1
    """,
    """
    REPLACE INTO scheduling_policy_events (sequence, at, reason, roster_version, effective)
    SELECT sequence, 0, 'baseline', roster_version, 'replaced' FROM scheduling_policy_events LIMIT 1
    """,
  ]
  for replace in replaces {
    #expect(
      try outcome(of: replace, in: harness.database, rows: policyEvents)
        == .refused("scheduling_policy_events is append-only"))
  }
  let count = try harness.scalar("SELECT count(*) FROM scheduling_policy_events")
  try harness.database.withConnection {
    try $0.run(
      """
      INSERT INTO scheduling_policy_events (at, reason, roster_version, effective)
      VALUES (0, 'baseline', 0, 'appended')
      """)
  }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_policy_events") == count + 1)
}

// MARK: - Migration

/// The coordinator database of the release before the replace guards, with the request floors, though that release
/// had none: this engine's queue, which writes the fixture, raises a node's latest time in them with every claim and
/// heartbeat it takes.
private let seventhRelease = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: SQLiteReplayStore.migrations + RequestFloorStore.migrations
    + Array(CoordinatorDatabase.queueMigrations.prefix(6)) + Array(RosterStore.migrations.prefix(1)))

private func objects(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT type || ' ' || name FROM sqlite_schema ORDER BY type, name") {
      try $0.text(0)
    }
      + connection.rows(
        "SELECT component || ' ' || version FROM schema_migrations ORDER BY component, version"
      ) { try $0.text(0) }
  }
}

private let rosters: StaticString = """
  SELECT json_array(version, hex(content_hash), hex(previous_hash), epoch, issued_at, development, hex(object),
    accepted_at)
  FROM rosters ORDER BY version
  """

/// The schema objects and migrations of the database `open` opens, and the rows of each of its append-only tables.
private func contents(of open: () throws -> Database) throws -> (objects: [String], rows: [[String]]) {
  let database = try open()
  let rows = try database.withConnection { connection in
    try [jobEvents, nodeEvents, developmentKeyAcceptances, schedulingTunings, policyEvents, rosters].map {
      rows in
      try connection.rows(rows) { try $0.text(0) }
    }
  }
  return (try objects(of: database), rows)
}

/// A database of the release before, holding a roster, a job's history, a node event, development-key
/// acceptances, a tuning and policy events.
private func seventhReleaseDatabase(in directory: String, fleet: Fleet) async throws -> JobRecord {
  let database = try StateDatabase.open(seventhRelease, in: directory, at: Fleet.start)
  let bounded = try fleet.successor(of: fleet.roster) { $0.scheduling = Fleet.schedulingBounds }
  let held = try storedInAReleaseBefore([fleet.roster, bounded], in: database, fleet: fleet)
  let queue = JobQueue(
    database: database, roster: held, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  _ = try await queue.publishPrekey(try fleet.publishedPrekey())
  guard case .created(let job) = try await queue.submit(try fleet.jobSpec()) else {
    throw HarnessError.notCreated
  }
  _ = try await queue.heartbeat(try fleet.heartbeat())
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
  _ = try await queue.heartbeat(
    try fleet.heartbeat(by: Fleet.otherMac, running: [AttemptReference(jobID: job.jobID, attempt: 1)]))
  _ = try await queue.tune(try fleet.tuning(settings { $0.offerTimeoutSeconds = 90 }))
  return job
}

/// Queue 7 and roster 2 apply after a snapshot and keep every row; the queue carries on, its logs refuse a replace,
/// and opening again applies nothing and takes no snapshot.
@Test(.timeLimit(.minutes(1))) func theReplaceGuardsApplyToAnExistingCoordinatorDatabase() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let job = try await seventhReleaseDatabase(in: directory.path, fleet: fleet)
  let before = try contents {
    try StateDatabase.open(seventhRelease, in: directory.path, at: Fleet.start + 5)
  }
  #expect(before.rows.allSatisfy { !$0.isEmpty })
  let open = try StateDatabase.open(seventhRelease, in: directory.path, at: Fleet.start + 6).withConnection {
    try keysOpenToReplace(in: $0)
  }
  #expect(
    open == [
      "attempts (job_id, number)", "attempts (node_id, claim_unique_id)", "attempts (rowid)",
      "attempts (job_id, number) on update", "attempts (node_id, claim_unique_id) on update",
      "attempts (rowid) on update", "development_key_acceptances (signer, unique_id)",
      "enrollment_requests (request_id)", "enrollment_requests (token_id)", "enrollment_requests (rowid)",
      "enrollment_requests (rowid) on update", "job_events (job_id, sequence)",
      "job_recipients (job_id, node_id)",
      "jobs (job_id)", "jobs (submitter, unique_id)", "jobs (rowid)", "jobs (job_id) on update",
      "jobs (submitter, unique_id) on update", "jobs (rowid) on update",
      "node_events (node_id, job_id, attempt, reason)", "rosters (content_hash)", "rosters (version)",
      "scheduling_policy_events (sequence)", "scheduling_tunings (content_hash)",
      "scheduling_tunings (sequence)",
    ])
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    let migrated = try contents { database }
    after = migrated.objects
    #expect(before.objects.allSatisfy(after.contains))
    #expect(
      after.filter {
        !before.objects.contains($0) && !addedByRefusedSeconds.contains($0)
          && !addedByClockMigration.contains($0) && !addedByClockResets.contains($0)
          && !addedByRequestFloors.contains($0) && !addedByPartialReplaceGuards.contains($0)
          && !addedByRelayAdmission.contains($0) && !addedByClockSpells.contains($0)
          && !addedByStepAdopted.contains($0)
      }
        == addedByReplaceRefusal)
    #expect(migrated.rows == before.rows)
    #expect(
      try outcome(
        of: "REPLACE INTO job_events SELECT * FROM job_events LIMIT 1", in: database, rows: jobEvents)
        == .refused("job_events is append-only"))

    let queue = JobQueue(
      database: database, roster: RosterHolder(fleet: fleet.fleetTrust), clock: fleet.clock,
      sleeper: ManualSleepClock(), metrics: .forTests())
    #expect(try await queue.loadRoster().held?.head.rosterVersion == 2)
    #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .assigned)
    #expect(try await queue.schedulingState(for: Fleet.laptop).effective.offerTimeout == 90)
    guard case .created = try await queue.submit(try fleet.jobSpec()) else { throw HarnessError.notCreated }
    try await queue.sweep()
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// A migration that fails part way leaves no trigger and no ledger entry, and applies in full when retried. The clock's
/// migration, which applies first, stays applied.
@Test(.timeLimit(.minutes(1))) func anInterruptedReplaceGuardMigrationLeavesNoTraceAndAppliesWhenRetried()
  async throws
{
  let directory = try TemporaryDirectory()
  _ = try await seventhReleaseDatabase(in: directory.path, fleet: try Fleet())
  do {
    let database = try StateDatabase.open(seventhRelease, in: directory.path, at: Fleet.start + 1)
    // Its last trigger cannot be created, so the migration stops after the others.
    try database.withConnection {
      try $0.execute(
        "CREATE TRIGGER scheduling_policy_events_no_replace BEFORE DELETE ON jobs BEGIN SELECT 1; END")
    }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  let interrupted = try objects(
    of: StateDatabase.open(withClockMigration(seventhRelease), in: directory.path, at: Fleet.start + 20))
  #expect(interrupted.contains("clock 1"))
  #expect(!interrupted.contains("trigger job_events_no_replace"))
  #expect(!interrupted.contains("queue 7"))
  do {
    let database = try StateDatabase.open(
      withClockMigration(seventhRelease), in: directory.path, at: Fleet.start + 30)
    try database.withConnection { try $0.execute("DROP TRIGGER scheduling_policy_events_no_replace") }
  }
  let retried = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(addedByReplaceRefusal.allSatisfy(try objects(of: retried).contains))
  #expect(try retried.withConnection { try keysOpenToReplace(in: $0) } == [])
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and opens the
/// snapshot taken before the migration once it is restored, with every row as it was.
@Test(.timeLimit(.minutes(1))) func restoringThePreReplaceGuardSnapshotGoesBackToTheReleaseBefore()
  async throws
{
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let job = try await seventhReleaseDatabase(in: directory.path, fleet: fleet)
  let before = try contents {
    try StateDatabase.open(seventhRelease, in: directory.path, at: Fleet.start + 5)
  }
  // The release that added the migration went back by a restore; the clock migration after it, which a restore
  // never drops, is left out (ClockMigrationTests).
  _ = try StateDatabase.open(releaseBeforeClock, in: directory.path, at: Fleet.start + 10)
  #expect(throws: (any Error).self) {
    try StateDatabase.open(seventhRelease, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  _ = try Snapshots.restore(
    seventhRelease, in: directory.path, snapshot: snapshot, at: Fleet.start + 30, trust: fleet.fleetTrust)
  let restored = try StateDatabase.open(seventhRelease, in: directory.path, at: Fleet.start + 40)
  let back = try contents { restored }
  #expect(back.objects == before.objects)
  #expect(back.rows == before.rows)
  let loaded = try rosterLoadedByAReleaseBefore(from: restored, fleet: fleet)
  #expect(loaded.current?.roster.rosterVersion == 2)
  let queue = JobQueue(
    database: restored, roster: loaded, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .assigned)
}
