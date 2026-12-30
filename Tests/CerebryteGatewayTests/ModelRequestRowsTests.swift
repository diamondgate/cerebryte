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

/// How many requests have a row in `database`, and how many replay records it holds past `baseline`.
private func recorded(in database: Database, past baseline: Int64 = 0) throws -> [Int64] {
  let rows = try database.withConnection {
    try $0.row("SELECT count(*) FROM model_requests") { try $0.integer(0) }
  }
  return [rows ?? 0, try replayRecords(in: database) - baseline]
}

/// Where a commit is made to fail: the replay record's insert, the row's, or the commit itself.
enum CommitFault: CaseIterable {
  case replayRecord, row, commit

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

/// A commit that fails anywhere, at the replay record's insert, the row's, or the commit itself, leaves neither the
/// row nor the replay record, and a gateway started again on the file finds neither; a commit that completes leaves
/// both, which a restart finds.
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
    #expect(throws: ModelRequestRejection.object(.replayStoreUnavailable)) {
      try ModelRequestRows.commit(
        checked, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: database,
        at: scene.clock.unixSeconds,
        prunedBefore: 0)
    }
    #expect(try recorded(in: database, past: baseline) == [0, 0])
  }
  do {
    let restarted = try StateDatabase.open(GatewayDatabase.kind, in: path, at: scene.clock.unixSeconds)
    #expect(try recorded(in: restarted, past: baseline) == [0, 0])
    let (next, verifier) = try scene.checked(try scene.start(), on: restarted)
    _ = try ModelRequestRows.commit(
      next, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: restarted,
      at: scene.clock.unixSeconds,
      prunedBefore: 0)
  }
  let again = try StateDatabase.open(GatewayDatabase.kind, in: path, at: scene.clock.unixSeconds)
  #expect(try recorded(in: again, past: baseline) == [1, 1])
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
    prunedBefore: 0)
  #expect(throws: ModelRequestRejection.object(.checkedByAnotherVerifier)) {
    try ModelRequestRows.commit(
      second, presence: nil, reservation: 1, by: verifier, signer: Fleet.laptop, in: database,
      at: scene.clock.unixSeconds,
      prunedBefore: 0)
  }
  let lateID = SignedObjectHeader.newUniqueID()
  let (late, lateVerifier) = try scene.checked(try scene.start(uniqueID: lateID), on: database)
  _ = try SQLiteReplayStore(database: database).insert(
    ReplayKey(signer: .rosterKey(Fleet.laptop), uniqueID: lateID),
    retainUntil: Date(timeIntervalSince1970: 1e10),
    at: scene.clock.now())
  #expect(throws: ModelRequestRejection.object(.replayed)) {
    try ModelRequestRows.commit(
      late, presence: nil, reservation: 1, by: lateVerifier, signer: Fleet.laptop, in: database,
      at: scene.clock.unixSeconds,
      prunedBefore: 0)
  }
  #expect(try recorded(in: database, past: baseline) == [1, 2])
}

/// The floor of the rows' retention is the replay window: a request's signed lifetime, at most, and the clock
/// tolerance either side, from the constants the request's verifier holds it to, so a longer lifetime raises it. A
/// retention below it is refused at load. An ended row is let go only after the retention, at a later commit, and a
/// repeat inside it is answered from the row, never started again.
@Test(.timeLimit(.minutes(1))) func anEndedRowIsKeptForTheReplayWindowAtLeast() async throws {
  let (lifetime, tolerance) = (ModelRequestObject.maximumLifetime, SignedObjectVerifier.clockTolerance)
  #expect(ModelRequests.replayWindow == lifetime + 2 * tolerance)
  #expect(ModelRequests.replayWindow == 360)
  #expect(GatewaySettings.modelRequestRetentionRange.lowerBound == ModelRequests.replayWindow)
  var below = GatewaySettings()
  below.modelRequestRetentionSeconds = ModelRequests.replayWindow - 1
  #expect(
    throws: GatewaySettingOutOfRange(
      name: GatewaySettings.modelRequestRetentionName, value: ModelRequests.replayWindow - 1,
      range: GatewaySettings.modelRequestRetentionRange)
  ) { try below.validate() }
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelRequestRetentionSeconds = ModelRequests.replayWindow
  let transport = FakeTransport([completedReply, completedReply, completedReply])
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
  scene.clock.advance(by: 2)
  gateway.requests.sweep()
  #expect(gateway.start(start) == .failure(.modelRequest(.object(.expired))))
  _ = try await gateway.readToEnd(try gateway.start(try scene.start()).get())
  #expect(try gateway.row(id) == nil)
  #expect(gateway.transport.requests.count == 3)
}

/// Gateway migration 2 adds the table of model requests and changes nothing held: the identity, the rosters and the
/// replay records carry on. An older gateway refuses the migrated database as written by a newer engine, and going
/// back is by the snapshot taken before the migration; migrating again from it adds the table again.
@Test(.timeLimit(.minutes(1))) func theModelRequestsMigrationIsUndoneByItsSnapshot() throws {
  let scene = try GatewayScene()
  let earlier = DatabaseKind(
    name: GatewayDatabase.kind.name, applicationID: GatewayDatabase.applicationID,
    migrations: GatewayDatabase.kind.migrations.filter { !($0.component == "gateway" && $0.version == 2) })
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
    #expect(try recorded(in: migrated) == [0, 1])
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
  #expect(try recorded(in: again) == [0, 1])
}

/// A recorded presence is read back from a row in one place only, the rows of the model requests: no other source
/// may make one from bytes of its own.
@Test(.timeLimit(.minutes(1))) func aRecordedPresenceIsReadBackOnlyFromARow() throws {
  let sources = repositoryFile("Sources")
  let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
  var callers: [String] = []
  for case let file as URL in files where file.pathExtension == "swift" {
    let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
    let uses = lines.filter {
      !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") && $0.contains("rehydratingFromRow")
    }
    callers += uses.map { _ in file.lastPathComponent }
  }
  // The declaration, and the one call.
  #expect(callers.sorted() == ["GrantEvaluator.swift", "ModelRequestRows.swift"])
}

private func tables(in database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT name FROM sqlite_schema WHERE type = 'table'") { try $0.text(0) }
  }
}
