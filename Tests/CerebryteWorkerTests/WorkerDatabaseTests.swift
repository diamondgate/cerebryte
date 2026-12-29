import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

@Test(.timeLimit(.minutes(1))) func theWorkerSchemaIsAsShipped() throws {
  let database = try inMemoryWorkerDatabase()
  let schema = try database.withConnection { connection throws in
    try connection.rows(
      "SELECT type || ' ' || name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    ) { try $0.text(0) }
  }
  #expect(
    schema == [
      "index attempts_open", "index outbox_pending", "index replay_entries_by_retain_until",
      "table attempts", "table clock_events", "table clock_mark", "table clock_spell", "table node",
      "table outbox",
      "table replay_entries", "table roster_checkpoint",
      "table rosters", "table schema_migrations", "table worker_events",
      "trigger attempts_ended_are_final", "trigger attempts_no_replace",
      "trigger attempts_no_replacing_update",
      "trigger clock_events_no_delete", "trigger clock_events_no_replace",
      "trigger clock_events_no_update", "trigger clock_mark_lowered_only_by_a_reset",
      "trigger clock_mark_no_delete", "trigger clock_mark_no_replace",
      "trigger clock_mark_quarantined_only_by_its_events", "trigger clock_spell_never_lowered",
      "trigger clock_spell_no_replace",
      "trigger node_no_delete", "trigger node_no_replace",
      "trigger node_no_update", "trigger outbox_answers_are_final", "trigger outbox_no_replace",
      "trigger outbox_no_replacing_update",
      "trigger rosters_chain", "trigger rosters_no_delete", "trigger rosters_no_replace",
      "trigger rosters_no_update", "trigger worker_events_no_delete", "trigger worker_events_no_replace",
      "trigger worker_events_no_update",
    ])
}

/// A shipped migration is never edited; the checksums recorded in every worker database must stay these.
@Test(.timeLimit(.minutes(1))) func theWorkerMigrationIsAsShipped() throws {
  let database = try inMemoryWorkerDatabase()
  let checksums = try database.withConnection { connection throws in
    try connection.rows(
      """
      SELECT component, version, lower(hex(checksum)) FROM schema_migrations WHERE component IN ('worker', 'clock')
      ORDER BY component, version
      """
    ) { "\(try $0.text(0)) \(try $0.integer(1)) \(try $0.text(2))" }
  }
  #expect(
    checksums == [
      "clock 1 c281e0973945c4c132ad095dc45e23220278443ce19998a150b526ae2e263757",
      "clock 2 4ad6455a82b69239fec50be10dc58900ec398998d19acfee10bdf96d108bbe0f",
      "clock 3 4be3666259c6c760a50cded8dff87c1269b12acaf40bb6385a4825a74ac0d0a7",
      "worker 1 9b9965ac962821c3dd40a57d70e3adaf6f951428fa70cadd1789b9140ba73e21",
      "worker 2 919828df80386ac68485be6c8cc0ed13be41d0449c7cb25cc4360daf91e5667a",
      "worker 3 7952ef63f6edb345cba5319ea5501a9eed0203c91a036d3fba3815259efd92d9",
    ])
  #expect(
    WorkerDatabase.kind.migrations.map { "\($0.component) \($0.version)" } == [
      "replay 1", "clock 1", "clock 2", "clock 3", "roster 1", "roster 2", "worker 1", "worker 2", "worker 3",
    ])
}

/// No table of the worker's database has a foreign key into the clock event log, so clock migration 3 drops the old
/// log with no row of another table pointing at it.
@Test(.timeLimit(.minutes(1))) func noWorkerTableHasAForeignKeyIntoTheClockEventLog() throws {
  let keys = try inMemoryWorkerDatabase().withConnection { connection in
    try connection.rows(
      """
      SELECT key."table" FROM sqlite_schema, pragma_foreign_key_list(sqlite_schema.name) AS key
      WHERE sqlite_schema.type = 'table'
      """
    ) { try $0.text(0) }
  }
  #expect(!keys.isEmpty)
  #expect(!keys.contains("clock_events"))
}

@Test(.timeLimit(.minutes(1))) func theWorkerDatabaseIsStampedAndReopeningAppliesNothing() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
    #expect(try ledgerRows(in: database) == 9)
    try database.withConnection { try $0.appendEvent(at: Fleet.start, .admitted, reason: "kept") }
  }
  let reopened = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 5)
  #expect(try ledgerRows(in: reopened) == 9)
  #expect(try reopened.withConnection { try $0.events() }.map(\.reason) == ["kept"])
  #expect(try Snapshots.list(WorkerDatabase.kind, in: directory.path).isEmpty)
  #expect(WorkerDatabase.applicationID == 0x4342_574B)
}

/// A coordinator database, or any other, under the worker's file name is never opened as the worker's.
@Test(.timeLimit(.minutes(1))) func aDatabaseOfAnotherKindIsNotOpenedAsTheWorkers() throws {
  let directory = try TemporaryDirectory()
  let impostor = DatabaseKind(
    name: WorkerDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: CoordinatorDatabase.kind.migrations)
  _ = try StateDatabase.open(impostor, in: directory.path, at: Fleet.start)
  #expect(throws: StorageError.foreignDatabase) {
    try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  }
}

/// The worker migration runs in one transaction with its ledger row: one that fails part-way leaves nothing,
/// and the next open runs it again from the start. The clock's and roster migration 2, which run before it, stay
/// applied.
@Test(.timeLimit(.minutes(1))) func anInterruptedWorkerMigrationLeavesNothingAndRunsAgain() throws {
  let directory = try TemporaryDirectory()
  let earlier = DatabaseKind(
    name: WorkerDatabase.kind.name, applicationID: WorkerDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1)))
  // The clock's migration and roster migration 2 run before the worker's and commit on their own, so the earlier
  // engine refuses the database left, which is read here as one with those too.
  let beforeWorker = DatabaseKind(
    name: WorkerDatabase.kind.name, applicationID: WorkerDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + ClockMarkStore.migrations + RosterStore.migrations)
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    // A table in the way makes the migration fail after it has created the tables before it.
    try database.withConnection { try $0.execute("CREATE TABLE worker_events (x INTEGER) STRICT") }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 1)
  }
  #expect(throws: StorageError.self) {
    try StateDatabase.open(earlier, in: directory.path, at: Fleet.start + 2)
  }
  do {
    let database = try StateDatabase.open(beforeWorker, in: directory.path, at: Fleet.start + 2)
    #expect(try tableCount("attempts", in: database) == 0)
    #expect(try ledgerRows(in: database) == 6)
    try database.withConnection { try $0.execute("DROP TABLE worker_events") }
  }
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 3)
  #expect(try tableCount("attempts", in: database) == 1)
  #expect(try ledgerRows(in: database) == 9)
}

@Test(.timeLimit(.minutes(1))) func theEventLogAndThePinnedNodeAreAppendOnly() throws {
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    try connection.appendEvent(at: Fleet.start, .admitted, reason: "first")
    try connection.run(
      "INSERT INTO node (slot, node_id, public_key, pinned_at) VALUES (1, 'mac-1', x'00', 0)")
  }
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE worker_events SET reason = 'edited'") }, { try $0.run("DELETE FROM worker_events") },
    { try $0.run("UPDATE node SET node_id = 'mac-2'") }, { try $0.run("DELETE FROM node") },
    { try $0.run("INSERT INTO node (slot, node_id, public_key, pinned_at) VALUES (2, 'mac-2', x'00', 0)") },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try database.withConnection(change) }
  }
  #expect(try database.withConnection { try $0.events() }.map(\.reason) == ["first"])
}

/// Every guarded table refuses a replace on every key, and an update onto another row's key, read from the schema
/// and tried on rows seeded in each: two attempts and two results, so an update can be tried.
@Test(.timeLimit(.minutes(1))) func everyGuardedWorkerTableRefusesAReplace() throws {
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    try NodeIdentity.pin(
      Fleet.mac, publicKey: try SoftwareCompositeSigningKey().publicKey, in: connection, at: 0)
    try connection.appendEvent(at: Fleet.start, .admitted, reason: "seeded")
    try connection.execute(
      """
      INSERT INTO rosters (version, content_hash, previous_hash, epoch, issued_at, development, object, accepted_at)
      VALUES (1, zeroblob(32), NULL, 1, 0, 1, x'00', 0);
      INSERT INTO clock_events (at, event, high_water, to_state) VALUES (0, 'started', 0, 'ok');
      INSERT INTO clock_spell (slot, first_sequence, began_from, at, high_water, from_state, to_state, changes,
        exhausted_readings)
      VALUES (1, 1, 'ok', 0, 0, 'ok', 'unconfirmed', 1, 1);
      """)
    for jobID in [sampleJobID, otherJobID] {
      let admitted = try connection.insertAttempt(sampleAttempt(jobID: jobID))
      let entry = OutboxEntry(
        reference: AttemptReference(jobID: jobID, attempt: 1), outcome: .succeeded, exitCode: 0, reason: nil,
        object: Data([1]), queuedAt: Fleet.start)
      let queued = try connection.enqueue(entry)
      #expect(admitted && queued)
    }
    #expect(
      try appendOnlyTables(in: connection) == [
        "clock_events", "clock_mark", "node", "rosters", "worker_events",
      ])
    #expect(
      try guardedTables(in: connection) == [
        "attempts", "clock_events", "clock_mark", "clock_spell", "node", "outbox", "rosters", "worker_events",
      ])
    let check = try checkReplaceGuards(in: connection)
    #expect(check.openKeys == [])
    #expect(check.replacedKeys == [])
    #expect(check.unchecked == [])
  }
}

private let workerEvents: StaticString = """
  SELECT json_array(sequence, at, job_id, attempt, event, reason) FROM worker_events ORDER BY sequence
  """

@Test(.timeLimit(.minutes(1))) func theEventLogRefusesAReplace() throws {
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    try connection.appendEvent(at: Fleet.start, .admitted, reason: "first")
  }
  for replace: StaticString in [
    "INSERT OR REPLACE INTO worker_events (sequence, at, event, reason) VALUES (1, 0, 'admitted', 'replaced')",
    "REPLACE INTO worker_events (sequence, at, event, reason) VALUES (1, 0, 'admitted', 'replaced')",
  ] {
    #expect(
      try outcome(of: replace, in: database, rows: workerEvents) == .refused("worker_events is append-only"))
  }
  try database.withConnection { connection throws in
    try connection.appendEvent(at: Fleet.start + 1, .admitted, reason: "second")
  }
  #expect(try database.withConnection { try $0.events() }.map(\.reason) == ["first", "second"])
}

private let pinnedNode: StaticString =
  "SELECT json_array(slot, node_id, hex(public_key), pinned_at) FROM node"

@Test(.timeLimit(.minutes(1))) func thePinnedNodeRefusesAReplace() throws {
  let database = try inMemoryWorkerDatabase()
  let key = try SoftwareCompositeSigningKey()
  try database.withConnection { try NodeIdentity.pin("mac-1", publicKey: key.publicKey, in: $0, at: 0) }
  for replace: StaticString in [
    "INSERT OR REPLACE INTO node (slot, node_id, public_key, pinned_at) VALUES (1, 'mac-2', x'00', 0)",
    "REPLACE INTO node (slot, node_id, public_key, pinned_at) VALUES (1, 'mac-2', x'00', 0)",
  ] {
    #expect(try outcome(of: replace, in: database, rows: pinnedNode) == .refused("the node id is pinned"))
  }
  #expect(throws: (any Error).self) {
    try database.withConnection { try NodeIdentity.pin("mac-2", publicKey: key.publicKey, in: $0, at: 0) }
  }
  #expect(try NodeIdentity.pinnedNode(in: database)?.nodeID == "mac-1")
}

/// Roster migration 2 and worker migration 2 only add the replace guards: a worker database of the release before
/// keeps its pinned node, rosters and events, after a snapshot, and its event log carries on.
@Test(.timeLimit(.minutes(1))) func theReplaceGuardsApplyToAnExistingWorkerDatabase() throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let earlier = DatabaseKind(
    name: WorkerDatabase.kind.name, applicationID: WorkerDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1))
      + Array(WorkerDatabase.workerMigrations.prefix(1)))
  let key = try SoftwareCompositeSigningKey()
  let kept: [String]
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    try database.withConnection { connection throws in
      try NodeIdentity.pin(Fleet.mac, publicKey: key.publicKey, in: connection, at: 0)
      try connection.appendEvent(at: Fleet.start, .admitted, reason: "kept")
    }
    #expect(
      try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
        .adopt(fleet.roster.encoded, onto: nil).adopted)
    kept = try workerRows(of: database)
  }
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start + 10)
  #expect(try Snapshots.list(WorkerDatabase.kind, in: directory.path).count == 1)
  #expect(try workerRows(of: database) == kept)
  #expect(try database.withConnection { try keysOpenToReplace(in: $0) } == [])
  try database.withConnection { try $0.appendEvent(at: Fleet.start + 10, .admitted, reason: "after") }
  #expect(try database.withConnection { try $0.events() }.map(\.reason) == ["kept", "after"])
  #expect(
    try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock).load().chainLength == 1)
}

/// Clock migration 1 adds the guard's mark to a worker database of the release before, after a snapshot, seeded
/// from the time that release last migrated; the pinned node, rosters and events are kept, and the first start
/// after it is unconfirmed, as a system clock past the seed cannot be told from a step.
@Test(.timeLimit(.minutes(1))) func theClockMigrationAppliesToAnExistingWorkerDatabase() throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let earlier = DatabaseKind(
    name: WorkerDatabase.kind.name, applicationID: WorkerDatabase.applicationID,
    migrations: WorkerDatabase.kind.migrations.filter { $0.component != "clock" })
  let kept: [String]
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    try database.withConnection { connection throws in
      try NodeIdentity.pin(
        Fleet.mac, publicKey: try SoftwareCompositeSigningKey().publicKey, in: connection, at: 0)
      try connection.appendEvent(at: Fleet.start, .admitted, reason: "kept")
    }
    #expect(
      try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
        .adopt(fleet.roster.encoded, onto: nil).adopted)
    kept = try workerRows(of: database)
  }
  fleet.clock.advance(by: 600)
  do {
    let database = try StateDatabase.open(
      WorkerDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    #expect(try Snapshots.list(WorkerDatabase.kind, in: directory.path).count == 1)
    #expect(try workerRows(of: database) == kept)
    #expect(
      try database.withConnection { connection throws in
        try connection.row("SELECT high_water FROM clock_mark WHERE slot = 1") { try $0.integer(0) }
      } == Fleet.start)
    let clockGuard = try NodeClocks.worker(following: fleet.clock).clockGuard(on: database)
    #expect(clockGuard.status.state == .unconfirmed)
  }
  #expect(throws: StorageError.schemaNewerThanEngine(component: "clock", version: 1)) {
    try StateDatabase.open(earlier, in: directory.path, at: fleet.clock.unixSeconds)
  }
}

/// The clock's migration applies right after the replay store's, before the roster's and the worker's the same
/// upgrade brings, so it seeds the mark from when an earlier start last migrated, not from the upgrade's own rows:
/// a worker upgraded an hour later starts unconfirmed, at that mark.
@Test(.timeLimit(.minutes(1))) func anUpgradeSeedsTheWorkersMarkFromTheReleaseBefore() throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let earlier = DatabaseKind(
    name: WorkerDatabase.kind.name, applicationID: WorkerDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + Array(RosterStore.migrations.prefix(1))
      + Array(WorkerDatabase.workerMigrations.prefix(1)))
  _ = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
  fleet.clock.advance(by: 3_600)
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  let clockGuard = try NodeClocks.worker(following: fleet.clock).clockGuard(on: database)
  #expect(clockGuard.status.state == .unconfirmed)
  #expect(clockGuard.status.highWater == Fleet.start)
}

/// Every row of the pinned node, the event log and the roster chain.
private func workerRows(of database: Database) throws -> [String] {
  try database.withConnection { connection throws in
    try connection.rows(pinnedNode) { try $0.text(0) } + connection.rows(workerEvents) { try $0.text(0) }
      + connection.rows("SELECT json_array(version, hex(object)) FROM rosters ORDER BY version") {
        try $0.text(0)
      }
  }
}

/// The phase table of docs/spec/worker.md, written out independently of the code.
private let allowedMoves: Set<String> = [
  "admitted start_requested", "admitted dropped", "admitted refusing",
  "start_requested told_started", "start_requested dropped", "start_requested refusing",
  "told_started executing", "told_started finished", "told_started refusing", "told_started fenced",
  "executing finished", "executing fenced",
  "finished reported", "refusing reported",
]

@Test(.timeLimit(.minutes(1))) func everyPhasePairMatchesTheTable() {
  for from in AttemptPhase.allCases {
    for to in AttemptPhase.allCases {
      #expect(
        from.canMove(to: to) == allowedMoves.contains("\(from.rawValue) \(to.rawValue)"),
        "\(from.rawValue) to \(to.rawValue)")
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aPhaseMovesOnlyAlongTheTableAndFromWhereItIs() throws {
  let database = try inMemoryWorkerDatabase()
  let attempt = sampleAttempt()
  try database.withConnection { connection throws in
    #expect(try connection.insertAttempt(attempt))
    #expect(throws: AttemptPhaseError.notAllowed(from: .admitted, to: .executing)) {
      try connection.move(attempt.reference, from: .admitted, to: .executing, at: Fleet.start)
    }
    // Not where the caller thinks it is: nothing changes.
    #expect(try !connection.move(attempt.reference, from: .startRequested, to: .toldStarted, at: Fleet.start))
    #expect(try connection.move(attempt.reference, from: .admitted, to: .startRequested, at: Fleet.start))
    #expect(
      try connection.move(attempt.reference, from: .startRequested, to: .toldStarted, at: Fleet.start + 1))
    #expect(try connection.move(attempt.reference, from: .toldStarted, to: .executing, at: Fleet.start + 2))
    let stored = try #require(try connection.attempt(attempt.reference))
    #expect(stored.phase == .executing)
    #expect(stored.toldStartedAt == Fleet.start + 1)
    #expect(stored.executingAt == Fleet.start + 2)
    #expect(try connection.move(attempt.reference, from: .executing, to: .fenced, at: Fleet.start + 3))
    #expect(try #require(try connection.attempt(attempt.reference)).endedAt == Fleet.start + 3)
  }
  // An ended attempt never changes, whatever the caller does.
  #expect(throws: (any Error).self) {
    try database.withConnection { try $0.run("UPDATE attempts SET phase = 'executing'") }
  }
}

@Test(.timeLimit(.minutes(1))) func theAttemptRowRefusesImpossibleValues() throws {
  let database = try inMemoryWorkerDatabase()
  let refused: [StaticString] = [
    "UPDATE attempts SET phase = 'running'", "UPDATE attempts SET job_id = x'00'",
    "UPDATE attempts SET gpus = 2", "UPDATE attempts SET macos_vm_slots = 3",
    "UPDATE attempts SET memory_bytes = 0", "UPDATE attempts SET retry_safety = 'maybe'",
    "UPDATE attempts SET cancel_hash = x'00'", "UPDATE attempts SET executing_at = 1",
  ]
  for statement in refused {
    #expect(try database.withConnection { try $0.insertAttempt(sampleAttempt(number: 1)) })
    #expect(throws: (any Error).self) { try database.withConnection { try $0.run(statement) } }
    try database.withConnection { try $0.run("DELETE FROM attempts") }
  }
}

/// The insert re-checks the job's history in the transaction it runs in, so two admissions of the same attempt
/// make one row, and an attempt not above every attempt recorded, or after a side-effects attempt that began
/// executing here, makes none.
@Test(.timeLimit(.minutes(1))) func anAttemptIsRecordedOnlyAboveTheJobsHistory() throws {
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    #expect(try connection.insertAttempt(sampleAttempt(number: 2)))
    #expect(try !connection.insertAttempt(sampleAttempt(number: 2)))
    #expect(try !connection.insertAttempt(sampleAttempt(number: 1)))
    #expect(try connection.history(of: sampleJobID) == JobHistory(highestAttempt: 2, executed: true))
    #expect(try connection.insertAttempt(sampleAttempt(number: 3)))
    #expect(try connection.insertAttempt(sampleAttempt(number: 1, jobID: otherJobID)))
    #expect(try connection.history(of: "not hex") == JobHistory.none)
    #expect(try connection.history(of: String(repeating: "ab", count: 32)) == JobHistory.none)
  }
  for (safety, admitsLater) in [(RetrySafety.sideEffects, false), (.idempotent, true), (.checkpointed, true)]
  {
    let database = try inMemoryWorkerDatabase()
    try database.withConnection { connection throws in
      let first = sampleAttempt(number: 1, retrySafety: safety)
      #expect(try connection.insertAttempt(first))
      for (from, to) in [
        (AttemptPhase.admitted, AttemptPhase.startRequested), (.startRequested, .toldStarted),
        (.toldStarted, .executing),
      ] {
        #expect(try connection.move(first.reference, from: from, to: to, at: Fleet.start))
      }
      #expect(try connection.history(of: sampleJobID) == JobHistory(highestAttempt: 1, executed: true))
      #expect(try connection.insertAttempt(sampleAttempt(number: 2, retrySafety: safety)) == admitsLater)
    }
  }
}

/// A side-effects attempt not yet ended may still run, so no later attempt of the job is taken while it lasts;
/// once it ends without having run, a later one may be.
@Test(.timeLimit(.minutes(1))) func aLiveSideEffectsAttemptBlocksLaterOnes() throws {
  let moves: [(AttemptPhase, AttemptPhase)] = [(.admitted, .startRequested), (.startRequested, .toldStarted)]
  for live in 0...moves.count {
    let database = try inMemoryWorkerDatabase()
    try database.withConnection { connection throws in
      let first = sampleAttempt(number: 1, retrySafety: .sideEffects)
      #expect(try connection.insertAttempt(first))
      for (from, to) in moves.prefix(live) {
        #expect(try connection.move(first.reference, from: from, to: to, at: Fleet.start))
      }
      #expect(try connection.history(of: sampleJobID) == JobHistory(highestAttempt: 1, executed: true))
      #expect(try !connection.insertAttempt(sampleAttempt(number: 2, retrySafety: .sideEffects)))
    }
  }
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    let first = sampleAttempt(number: 1, retrySafety: .sideEffects)
    #expect(try connection.insertAttempt(first))
    #expect(try connection.move(first.reference, from: .admitted, to: .dropped, at: Fleet.start))
    #expect(try connection.history(of: sampleJobID) == JobHistory(highestAttempt: 1, executed: false))
    #expect(try connection.insertAttempt(sampleAttempt(number: 2, retrySafety: .sideEffects)))
  }
}

@Test(.timeLimit(.minutes(1))) func resourcesAreHeldUntilAnAttemptEnds() throws {
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    #expect(
      try connection.heldResources() == Resources(memoryBytes: 0, cpuMillis: 0, gpus: 0, macosVMSlots: 0))
    for number: Int64 in 1...2 { #expect(try connection.insertAttempt(sampleAttempt(number: number))) }
    #expect(
      try connection.heldResources()
        == Resources(memoryBytes: 2 << 30, cpuMillis: 2000, gpus: 2, macosVMSlots: 0))
    let first = sampleAttempt(number: 1).reference
    #expect(try connection.move(first, from: .admitted, to: .dropped, at: Fleet.start))
    #expect(
      try connection.heldResources()
        == Resources(memoryBytes: 1 << 30, cpuMillis: 1000, gpus: 1, macosVMSlots: 0))
  }
}

@Test(.timeLimit(.minutes(1))) func aResultWaitsInTheOutboxUntilAnswered() throws {
  let database = try inMemoryWorkerDatabase()
  try database.withConnection { connection throws in
    let entry = OutboxEntry(
      reference: AttemptReference(jobID: "not a content hash", attempt: 1), outcome: .refused, exitCode: nil,
      reason: "offer_mismatch", object: Data([1]), queuedAt: Fleet.start)
    #expect(try connection.enqueue(entry))
    // A second result for the same attempt never replaces the first.
    var replacement = entry
    replacement.object = Data([2])
    #expect(try !connection.enqueue(replacement))
    #expect(try connection.pendingResults() == [entry])
    try connection.replaceResultObject(of: entry.reference, with: Data([3]))
    #expect(try connection.pendingResults().map(\.object) == [Data([3])])
    try connection.markAnswered(entry.reference, answer: "accepted", at: Fleet.start + 1)
    #expect(try connection.pendingResults().isEmpty)
    #expect(try connection.hasResult(for: entry.reference))
  }
  #expect(throws: (any Error).self) {
    try database.withConnection { try $0.run("UPDATE outbox SET answered_at = NULL") }
  }
}

// MARK: Helpers

let sampleJobID = String(repeating: "0f", count: 32)
let otherJobID = String(repeating: "1e", count: 32)

func sampleAttempt(
  number: Int64 = 1, jobID: String = sampleJobID, retrySafety: RetrySafety = .idempotent
) -> WorkerAttempt {
  WorkerAttempt(
    reference: AttemptReference(jobID: jobID, attempt: number), spec: Data([0x01]), submitter: Fleet.laptop,
    jobClass: DiagnosticTask.jobClass, retrySafety: retrySafety, maxRuntimeSeconds: 60,
    specExpiresAt: Fleet.start + 3600,
    resources: Resources(memoryBytes: 1 << 30, cpuMillis: 1000, gpus: 1, macosVMSlots: 0), phase: .admitted,
    admittedAt: Fleet.start, offerExpiresAt: Fleet.start + 60)
}

func inMemoryWorkerDatabase() throws -> Database {
  let connection = try Connection.openInMemory()
  let pending = try Migrator.pending(WorkerDatabase.kind.migrations, in: connection)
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
