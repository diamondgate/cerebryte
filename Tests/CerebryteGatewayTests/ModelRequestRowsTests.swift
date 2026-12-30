import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

// The rows of the model requests the gateway committed (`model_requests`): written with the replay record in one
// transaction, both or neither, also across a restart; let go only after the replay window; added by a migration a
// snapshot undoes.

extension GatewayScene {
  /// `start` checked as new for `peer` by a verifier over `database`'s replay store.
  func checked(
    _ start: Data, by peer: String = Fleet.laptop, on database: Database
  ) throws -> (CheckedModelRequest, ModelRequestVerifier) {
    let verifier = ModelRequestVerifier(
      gatewayID: gatewayID, clock: clock, replayStore: SQLiteReplayStore(database: database))
    guard case .new(let checked) = try verifier.check(start, peer: peer, current: roster, highestEpochSeen: 1)
    else {
      throw NotEnded()
    }
    return (checked, verifier)
  }
}

/// How many requests have a row in `database`, how many replay records it holds past `baseline`, and how many
/// requests its journal holds.
private func recorded(in database: Database, past baseline: Int64 = 0) throws -> [Int64] {
  let rows = try database.withConnection {
    try $0.row("SELECT count(*) FROM model_requests") { try $0.integer(0) }
  }
  return [rows ?? 0, try replayRecords(in: database) - baseline, try journaled(in: database)]
}

/// How many requests the journal of `database` holds.
func journaled(in database: Database) throws -> Int64 {
  try database.withConnection { try $0.row("SELECT count(*) FROM model_usage") { try $0.integer(0) } } ?? 0
}

/// The default budgets, which a reservation of a few millionths of a USD always fits.
let standardBudgets = BudgetLimits(GatewaySettings())

/// A request's settlement at its reservation, as every end but a reply's normal one with its usage gives.
let reserved = Settlement(end: .shutdown, status: nil, dispatched: true, charge: nil)

/// Where a commit is made to fail: the replay record's insert, the row's, the journal's, or the commit itself.
enum CommitFault: CaseIterable {
  case replayRecord, row, journal, commit

  /// Makes the fault on `connection`'s next commit of a model request: temporary, so it goes with the connection.
  func inject(on connection: Connection) throws {
    switch self {
    case .replayRecord:
      try connection.execute(
        "CREATE TEMP TRIGGER fault BEFORE INSERT ON replay_entries BEGIN SELECT RAISE(ABORT, 'injected'); END"
      )
    case .row:
      try connection.execute(
        "CREATE TEMP TRIGGER fault BEFORE INSERT ON model_requests BEGIN SELECT RAISE(ABORT, 'injected'); END"
      )
    case .journal:
      try connection.execute(
        "CREATE TEMP TRIGGER fault BEFORE INSERT ON model_usage BEGIN SELECT RAISE(ABORT, 'injected'); END")
    case .commit:
      // A deferred foreign key the row's insert breaks, which SQLite checks only at the commit, and refuses it.
      try connection.execute(
        """
        CREATE TEMP TABLE fault_parent (id INTEGER PRIMARY KEY);
        CREATE TEMP TABLE fault_child (parent INTEGER REFERENCES fault_parent (id) DEFERRABLE INITIALLY DEFERRED);
        CREATE TEMP TRIGGER fault AFTER INSERT ON model_requests BEGIN INSERT INTO fault_child VALUES (1); END
        """)
    }
  }
}

/// A commit that fails anywhere, at the replay record's insert, the row's, the journal's, or the commit itself, leaves
/// none of the row, the replay record and the journal row, and a gateway started again on the file finds none; a
/// commit that completes leaves all three, which a restart finds.
@Test(.timeLimit(.minutes(1)), arguments: CommitFault.allCases)
func theRowAndTheReplayRecordAreBothWrittenOrNeither(fault: CommitFault) throws {
  let scene = try GatewayScene()
  let path = scene.directory.path
  let baseline: Int64
  do {
    let database = try scene.enrolled()
    baseline = try replayRecords(in: database)
    try database.withConnection { try fault.inject(on: $0) }
    let (checked, verifier) = try scene.checked(try scene.start(), on: database)
    #expect(throws: GatewayProblem.modelRequest(.object(.replayStoreUnavailable))) {
      try ModelRequestRows.commit(
        checked, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: database,
        at: scene.clock.unixSeconds,
        prunedBefore: 0, budgets: standardBudgets, admit: { nil })
    }
    #expect(try recorded(in: database, past: baseline) == [0, 0, 0])
  }
  do {
    let restarted = try StateDatabase.open(GatewayDatabase.kind, in: path, at: scene.clock.unixSeconds)
    #expect(try recorded(in: restarted, past: baseline) == [0, 0, 0])
    let (next, verifier) = try scene.checked(try scene.start(), on: restarted)
    _ = try ModelRequestRows.commit(
      next, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: restarted,
      at: scene.clock.unixSeconds,
      prunedBefore: 0, budgets: standardBudgets, admit: { nil })
  }
  let again = try StateDatabase.open(GatewayDatabase.kind, in: path, at: scene.clock.unixSeconds)
  #expect(try recorded(in: again, past: baseline) == [1, 1, 1])
}

/// A copy committed between another's check and its commit wins: the other is `replayed`, writing no row.
@Test(.timeLimit(.minutes(1))) func aCopyCommittedFirstLeavesTheOtherNoRow() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let baseline = try replayRecords(in: database)
  let start = try scene.start()
  let (first, verifier) = try scene.checked(start, on: database)
  let (second, _) = try scene.checked(start, on: database)
  _ = try ModelRequestRows.commit(
    first, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: database,
    at: scene.clock.unixSeconds,
    prunedBefore: 0, budgets: standardBudgets, admit: { nil })
  #expect(throws: GatewayProblem.modelRequest(.object(.checkedByAnotherVerifier))) {
    try ModelRequestRows.commit(
      second, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: database,
      at: scene.clock.unixSeconds,
      prunedBefore: 0, budgets: standardBudgets, admit: { nil })
  }
  let lateID = SignedObjectHeader.newUniqueID()
  let (late, lateVerifier) = try scene.checked(try scene.start(uniqueID: lateID), on: database)
  _ = try SQLiteReplayStore(database: database).insert(
    ReplayKey(signer: .rosterKey(Fleet.laptop), uniqueID: lateID),
    retainUntil: Date(timeIntervalSince1970: 1e10),
    at: scene.clock.now())
  #expect(throws: GatewayProblem.modelRequest(.object(.replayed))) {
    try ModelRequestRows.commit(
      late, presence: nil, reservation: 1, by: lateVerifier, signer: Fleet.laptop, in: database,
      at: scene.clock.unixSeconds,
      prunedBefore: 0, budgets: standardBudgets, admit: { nil })
  }
  #expect(try recorded(in: database, past: baseline) == [1, 2, 1])
}

/// The floor of the rows' retention is the replay window, a request's signed lifetime, at most, and the clock
/// tolerance either side, from the constants the request's verifier holds it to, so a longer lifetime raises it, and
/// the backwards limit on top, the most the system clock may be behind guarded time while work goes on. A retention
/// below it is refused at load. An ended
/// row is let go only after the retention, at a later commit, and a repeat inside the replay window is answered from
/// the row, never started again.
@Test(.timeLimit(.minutes(1))) func anEndedRowIsKeptForTheReplayWindowAtLeast() async throws {
  let (lifetime, tolerance) = (ModelRequestObject.maximumLifetime, SignedObjectVerifier.clockTolerance)
  #expect(ModelRequests.replayWindow == lifetime + 2 * tolerance)
  #expect(ModelRequests.replayWindow == 360)
  let backwards = ClockGuardSettings.defaults.backwardsLimitSeconds
  let floor = ModelRequests.replayWindow + backwards
  #expect(GatewaySettings().modelRequestRetentionRange.lowerBound == floor)
  for limit in [
    ClockGuardSettings.backwardsLimitRange.lowerBound, ClockGuardSettings.backwardsLimitRange.upperBound,
  ] {
    var settings = GatewaySettings()
    settings.clock.backwardsLimitSeconds = limit
    settings.modelRequestRetentionSeconds = ModelRequests.replayWindow + limit
    #expect(throws: Never.self) { try settings.validate() }
    settings.modelRequestRetentionSeconds -= 1
    #expect(
      throws: GatewaySettingOutOfRange(
        name: GatewaySettings.modelRequestRetentionName, value: ModelRequests.replayWindow + limit - 1,
        range: (ModelRequests.replayWindow + limit)...GatewaySettings.modelRequestRetentionMaximum)
    ) { try settings.validate() }
  }
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelRequestRetentionSeconds = floor
  let transport = FakeTransport([completedReply, completedReply, completedReply, completedReply])
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings, transport: transport)
  // The verifier holds a request to those same bounds: no longer a lifetime, and issued no further ahead.
  #expect(
    gateway.start(try scene.start(lifetime: lifetime + 1))
      == .failure(.modelRequest(.object(.lifetimeTooLong))))
  #expect(
    gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds + tolerance + 1))
      == .failure(.modelRequest(.object(.notYetValid))))
  // Issued as late as the tolerance allows, so its copies verify for the longest.
  let start = try scene.start(issuedAt: scene.clock.unixSeconds + tolerance, lifetime: lifetime)
  let id = try gateway.start(start).get()
  #expect(try await gateway.readToEnd(id).end == .completed)
  #expect(try await gateway.ended(id) == "completed")
  scene.clock.advance(by: TimeInterval(ModelRequests.replayWindow) - 1)
  gateway.requests.sweep()
  #expect(gateway.start(start) == .success(id))
  _ = try await gateway.readToEnd(try gateway.start(try scene.start()).get())
  #expect(try gateway.row(id)?.state == "completed")
  // Past the replay window, within the backwards limit after it: the row is kept still.
  scene.clock.advance(by: TimeInterval(backwards))
  gateway.requests.sweep()
  #expect(gateway.start(start) == .failure(.modelRequest(.object(.expired))))
  _ = try await gateway.readToEnd(try gateway.start(try scene.start()).get())
  #expect(try gateway.row(id)?.state == "completed")
  scene.clock.advance(by: 2)
  gateway.requests.sweep()
  _ = try await gateway.readToEnd(try gateway.start(try scene.start()).get())
  #expect(try gateway.row(id) == nil)
  #expect(gateway.transport.requests.count == 4)
}

/// A request that runs longer than the rows' retention keeps its row: rows are let go by when they ended, never by
/// when they started. A row that ended as long ago is let go by the same commit.
@Test(.timeLimit(.minutes(1))) func aRequestRunningLongerThanTheRetentionKeepsItsRow() async throws {
  let scene = try GatewayScene()
  let retention = GatewaySettings().modelRequestRetentionRange.lowerBound
  var settings = GatewaySettings()
  settings.modelRequestRetentionSeconds = retention
  let gate = Gate()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings,
    transport: FakeTransport([completedReply, completedReply], gate: gate))
  defer { gate.open() }
  let running = try gateway.start(try scene.start()).get()
  let ended = try gateway.start(try scene.start()).get()
  _ = try gateway.requests.cancel(ModelRequests.text(of: ended), by: Fleet.laptop).get()
  // Read more often than the abandon time, so it runs on.
  var waited: Int64 = 0
  while waited <= retention {
    scene.clock.advance(by: 29)
    waited += 29
    gateway.requests.sweep()
    _ = try await gateway.requests.read(
      ModelRequests.text(of: running), from: 0, waiting: 0, by: Fleet.laptop
    )
    .get()
  }
  let (checked, verifier) = try scene.checked(try scene.start(), on: gateway.database)
  _ = try ModelRequestRows.commit(
    checked, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: gateway.database,
    at: scene.clock.unixSeconds, prunedBefore: scene.clock.unixSeconds - retention, budgets: standardBudgets,
    admit: { nil })
  #expect(try gateway.row(ended) == nil)
  #expect(try gateway.row(running)?.state == "running")
  gate.open()
  #expect(try await gateway.readToEnd(running).end == .completed)
  #expect(try gateway.row(running)?.state == "completed")
}

/// A row's state is `running` or one of the ends the gateway gives, and nothing else; its reply's length is null while
/// it runs, and once it ended a count of bytes or null, never below 0.
@Test(.timeLimit(.minutes(1))) func aRowsStateIsRunningOrAnEndTheGatewayGives() throws {
  let database = try inMemoryGatewayDatabase()
  let ends: [ModelRequestEnd] = [
    .completed, .canceled, .abandoned, .upstreamUnreachable, .upstreamCut, .credentialRefused, .replyTooLarge,
    .grantEnded, .shutdown,
  ]
  func insert(_ state: String, endedAt: Int64?, length: Int64?) throws {
    try database.withConnection { connection in
      try connection.run(
        """
        INSERT INTO model_requests
          (signer, unique_id, content_hash, route, presence_key, reservation, state, started_at, ended_at,
           reply_length)
        VALUES (?1, randomblob(16), zeroblob(32), 'claude-opus', NULL, 0, ?2, 0, ?3, ?4)
        """, .text(Fleet.laptop), .text(state), endedAt.map { .integer($0) } ?? .null,
        length.map { .integer($0) } ?? .null)
    }
  }
  try insert(ModelRequestRows.running, endedAt: nil, length: nil)
  for end in ends {
    try insert(end.rawValue, endedAt: 1, length: 0)
    try insert(end.rawValue, endedAt: 1, length: nil)
  }
  for state in ["", "other", "Completed", "running "] {
    #expect(throws: SQLiteError.self) { try insert(state, endedAt: 1, length: nil) }
  }
  #expect(throws: SQLiteError.self) { try insert(ModelRequestRows.running, endedAt: nil, length: 0) }
  #expect(throws: SQLiteError.self) { try insert(ModelRequestEnd.completed.rawValue, endedAt: 1, length: -1) }
}

/// The end records the reply's length; a restart that ends the requests its last run left running records none,
/// so its row holds null, never 0, and keeps a length recorded before.
@Test(.timeLimit(.minutes(1))) func anEndRecordsTheLengthAndARestartNone() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  var ids: [UUID] = []
  for _ in 0..<2 {
    let (checked, verifier) = try scene.checked(try scene.start(), on: database)
    let verified = try ModelRequestRows.commit(
      checked, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: database,
      at: scene.clock.unixSeconds, prunedBefore: 0, budgets: standardBudgets, admit: { nil })
    ids.append(verified.object.header.uniqueID)
  }
  func row(_ id: UUID) throws -> ModelRequestRow? {
    try ModelRequestRows.row(signer: Fleet.laptop, uniqueID: id, in: database)
  }
  #expect(try row(ids[0])?.length == nil)
  #expect(
    try ModelRequestRows.end(
      signer: Fleet.laptop, uniqueID: ids[0], as: .completed, length: 42, settlement: reserved,
      at: scene.clock.unixSeconds, in: database)?.settled?.charged == 1)
  #expect(
    try ModelRequestRows.end(
      signer: Fleet.laptop, uniqueID: ids[0], as: .canceled, length: 7, settlement: reserved,
      at: scene.clock.unixSeconds, in: database) == nil)
  #expect(
    try ModelRequestRows.endRunning(as: .shutdown, at: scene.clock.unixSeconds, in: database).requests == 1)
  #expect(try row(ids[0])?.state == "completed")
  #expect(try row(ids[0])?.length == 42)
  #expect(try row(ids[1])?.state == "shutdown")
  #expect(try row(ids[1])?.length == nil)
}

/// Gateway migration 2 adds the table of model requests and changes nothing held: the identity, the rosters and the
/// replay records carry on. An older gateway refuses the migrated database as written by a newer engine, and going
/// back is by the snapshot taken before the migration; migrating again from it adds the table again.
@Test(.timeLimit(.minutes(1))) func theModelRequestsMigrationIsUndoneByItsSnapshot() throws {
  let scene = try GatewayScene()
  let earlier = DatabaseKind(
    name: GatewayDatabase.kind.name, applicationID: GatewayDatabase.applicationID,
    migrations: GatewayDatabase.kind.migrations.filter { !($0.component == "gateway" && $0.version >= 2) })
  let path = scene.directory.path
  let rosters: Int64?
  do {
    let database = try StateDatabase.open(earlier, in: path, at: Fleet.start)
    let key = scene.gatewayKey.publicKey
    try database.withConnection {
      try GatewayIdentity.pin(GatewayScene.gateway, publicKey: key, in: $0, at: 0)
    }
    _ = try SQLiteReplayStore(database: database).insert(
      ReplayKey(signer: .rosterKey(Fleet.laptop), uniqueID: UUID()),
      retainUntil: Date(timeIntervalSince1970: 1e10),
      at: scene.clock.now())
    rosters = try database.withConnection { try $0.row("SELECT count(*) FROM node") { try $0.integer(0) } }
    #expect(try tables(in: database).contains("model_requests") == false)
  }
  do {
    let migrated = try StateDatabase.open(GatewayDatabase.kind, in: path, at: Fleet.start + 1)
    #expect(try tables(in: migrated).contains("model_requests"))
    #expect(try GatewayIdentity.pinnedNode(in: migrated)?.nodeID == GatewayScene.gateway)
    #expect(try recorded(in: migrated) == [0, 1, 0])
  }
  #expect(throws: StorageError.schemaNewerThanEngine(component: "gateway", version: 2)) {
    try StateDatabase.open(earlier, in: path, at: Fleet.start + 2)
  }
  let snapshots = try Snapshots.list(GatewayDatabase.kind, in: path)
  #expect(snapshots.count == 1)
  _ = try Snapshots.restore(earlier, in: path, snapshot: snapshots.first, at: Fleet.start + 3)
  do {
    let restored = try StateDatabase.open(earlier, in: path, at: Fleet.start + 4)
    #expect(try tables(in: restored).contains("model_requests") == false)
    #expect(try GatewayIdentity.pinnedNode(in: restored)?.nodeID == GatewayScene.gateway)
    #expect(
      try restored.withConnection { try $0.row("SELECT count(*) FROM node") { try $0.integer(0) } } == rosters
    )
  }
  let again = try StateDatabase.open(GatewayDatabase.kind, in: path, at: Fleet.start + 5)
  #expect(try tables(in: again).contains("model_requests"))
  #expect(try recorded(in: again) == [0, 1, 0])
}

/// Gateway migration 3 adds the usage journal and changes nothing held: the requests committed before carry on, in no
/// journal, and one recorded after is settled as zero. An older gateway refuses the migrated database as written by a
/// newer engine, and going back is by the snapshot taken before the migration, which holds every request the older
/// build knew; migrating again from it adds the journal again.
@Test(.timeLimit(.minutes(1))) func theUsageJournalMigrationIsUndoneByItsSnapshot() throws {
  let scene = try GatewayScene()
  let earlier = DatabaseKind(
    name: GatewayDatabase.kind.name, applicationID: GatewayDatabase.applicationID,
    migrations: GatewayDatabase.kind.migrations.filter { !($0.component == "gateway" && $0.version >= 3) })
  let path = scene.directory.path
  let before = UUID()
  func requests(in database: Database) throws -> Int64? {
    try database.withConnection { try $0.row("SELECT count(*) FROM model_requests") { try $0.integer(0) } }
  }
  do {
    let database = try StateDatabase.open(earlier, in: path, at: Fleet.start)
    try database.withConnection { connection in
      try connection.run(
        """
        INSERT INTO model_requests
          (signer, unique_id, content_hash, route, presence_key, reservation, state, started_at, ended_at)
        VALUES (?1, ?2, zeroblob(32), 'claude-opus', NULL, 5, 'running', 0, NULL)
        """, .text(Fleet.laptop), .blob(ModelRequestRows.bytes(of: before)))
    }
    #expect(try tables(in: database).contains("model_usage") == false)
  }
  do {
    let migrated = try StateDatabase.open(GatewayDatabase.kind, in: path, at: Fleet.start + 1)
    #expect(try tables(in: migrated).contains("model_usage"))
    #expect(try requests(in: migrated) == 1)
    #expect(try journaled(in: migrated) == 0)
    #expect(
      try ModelRequestRows.end(
        signer: Fleet.laptop, uniqueID: before, as: .shutdown, length: 0, settlement: reserved,
        at: Fleet.start + 1, in: migrated) == ModelRequestRows.RecordedEnd(settled: nil))
    #expect(try journaled(in: migrated) == 0)
  }
  #expect(throws: StorageError.schemaNewerThanEngine(component: "gateway", version: 3)) {
    try StateDatabase.open(earlier, in: path, at: Fleet.start + 2)
  }
  let snapshots = try Snapshots.list(GatewayDatabase.kind, in: path)
  #expect(snapshots.count == 1)
  _ = try Snapshots.restore(earlier, in: path, snapshot: snapshots.first, at: Fleet.start + 3)
  do {
    let restored = try StateDatabase.open(earlier, in: path, at: Fleet.start + 4)
    #expect(try tables(in: restored).contains("model_usage") == false)
    #expect(
      try ModelRequestRows.row(signer: Fleet.laptop, uniqueID: before, in: restored)?.state == "running")
  }
  let again = try StateDatabase.open(GatewayDatabase.kind, in: path, at: Fleet.start + 5)
  #expect(try tables(in: again).contains("model_usage"))
  #expect(try requests(in: again) == 1)
}

/// A recorded presence is read back from a row in one place only, the rows of the model requests: no other source
/// may make one from bytes of its own. Its initializers are its own file's, so outside it only
/// `RecordedPresence.rehydrating(fromRow:)` makes one: the rows call it once, and no other source names it, names
/// any other member of the type, a function reference or `.self` included, or extends it.
@Test(.timeLimit(.minutes(1))) func aRecordedPresenceIsReadBackOnlyFromARow() throws {
  let sources = repositoryFile("Sources")
  let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
  let member = try Regex(#"\bRecordedPresence\s*[.({<\[]|extension\s+RecordedPresence\b"#)
  let cast = try Regex(#"\bunsafe[A-Za-z]*Cast\b"#)
  var (callers, members, casts): ([String], [String], [String]) = ([], [], [])
  for case let file as URL in files where file.pathExtension == "swift" {
    let name = file.lastPathComponent
    let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter {
      !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
    }
    callers += lines.filter { $0.contains("rehydrating") }.map { _ in name }
    if file.path.contains("/Sources/CerebryteGateway/") {
      casts += lines.filter { $0.contains(cast) }.map {
        "\(name): \($0.trimmingCharacters(in: .whitespaces))"
      }
    }
    if name != "GrantEvaluator.swift" {
      members += lines.filter { $0.contains(member) }.map {
        "\(name): \($0.trimmingCharacters(in: .whitespaces))"
      }
    }
  }
  // The declaration, and the one call.
  let allowed =
    "ModelRequestRows.swift: presence: try row.optionalBlob(2)"
    + ".flatMap(RecordedPresence.rehydrating(fromRow:)),"
  let why =
    "Only GrantEvaluator.swift may name RecordedPresence's members, and outside it only the one allowed line may: "
    + "\(allowed) A new caller makes credit for a presence from bytes; it must read them from the gateway's own row, "
    + "and this test and the line above must be changed with it."
  #expect(callers.sorted() == ["GrantEvaluator.swift", "ModelRequestRows.swift"], Comment(rawValue: why))
  #expect(members == [allowed], Comment(rawValue: why))
  // A cast that skips the type's checks, to a generic type, an optional or a typealias, would pass the scan above.
  #expect(
    casts.isEmpty,
    "The gateway makes no unsafe cast, so none can make a recorded presence; exempt an exact line if one is needed."
  )
}

private func tables(in database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT name FROM sqlite_schema WHERE type = 'table'") { try $0.text(0) }
  }
}
