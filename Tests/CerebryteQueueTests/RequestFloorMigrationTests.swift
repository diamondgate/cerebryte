import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Request floor migration 1 adds, for each node, the latest `issued_at` of a claim or heartbeat the coordinator took
// from it, and the floors a reset of the coordinator's mark keeps from them (docs/spec/time.md, "Claims and
// heartbeats signed before a reset"); queue migration 10, which ships with it, seeds each node's latest from its last
// heartbeat, the latest of them the release before holds. No floor is kept for a reset that release applied. They
// only add, so a database of the release before carries on with every row; but a restore never drops a node's
// latest time, so going back is a copy of the state directory taken before the upgrade.

/// What request floor migration 1 and queue migration 10 add, as `objects(of:)` lists them.
let addedByRequestFloors = [
  "table node_request_floors", "table node_request_high_water", "trigger node_request_floors_no_delete",
  "trigger node_request_floors_no_replace", "trigger node_request_floors_no_update",
  "trigger node_request_high_water_never_lowered", "trigger node_request_high_water_no_delete",
  "trigger node_request_high_water_no_replace", "queue 10", "request_floor 1",
]

/// The coordinator database of the release before the request floors: every migration but theirs and queue 10.
private let releaseBefore = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: CoordinatorDatabase.kind.migrations.filter {
    $0.component != "request_floor" && !($0.component == "queue" && $0.version >= 10)
  }, replayHolds: CoordinatorDatabase.kind.replayHolds, carriesRosters: true)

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

private func highWater(in database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT node_id || ' ' || issued_at FROM node_request_high_water ORDER BY node_id") {
      try $0.text(0)
    }
  }
}

/// A database of the release before, its migrations applied at `Fleet.start`, holding a heartbeat from each Mac, the
/// other's 30 s later, as that release stored them.
private func releaseBeforeDatabase(in directory: String) throws {
  let database = try StateDatabase.open(releaseBefore, in: directory, at: Fleet.start)
  try database.withConnection { connection in
    for (node, issuedAt) in [(Fleet.mac, Fleet.start), (Fleet.otherMac, Fleet.start + 30)] {
      try connection.saveNode(
        NodeRow(
          nodeID: node, lastHeartbeatIssuedAt: issuedAt, lastHeartbeatReceivedAt: issuedAt,
          capacity: Fleet.defaultCapacity, liveness: .alive))
    }
  }
}

/// The migrations apply after a snapshot, add only their own objects, and seed each node's latest from its last
/// heartbeat; reopening applies nothing.
@Test(.timeLimit(.minutes(1))) func theRequestFloorMigrationAppliesToAnExistingCoordinatorDatabase()
  async throws
{
  let directory = try TemporaryDirectory()
  try releaseBeforeDatabase(in: directory.path)
  let before = try objects(of: StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 5))
  let after: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
    after = try objects(of: database)
    #expect(before.allSatisfy(after.contains))
    #expect(
      after.filter {
        !before.contains($0) && !addedByPartialReplaceGuards.contains($0)
          && !addedByRelayAdmission.contains($0)
      }
        == addedByRequestFloors)
    #expect(
      try highWater(in: database) == ["\(Fleet.mac) \(Fleet.start)", "\(Fleet.otherMac) \(Fleet.start + 30)"])
  }
  let reopened = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 20)
  #expect(try objects(of: reopened) == after)
  #expect(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).count == 1)
}

/// The seed takes each node's latest time from its last heartbeat, the only time of it the release before keeps, so it
/// covers heartbeats only: a claim that release took, signed after the node's last heartbeat, is above the floor a
/// reset then keeps, and a copy of it, its replay record pruned, is taken again. No seed margin closes that, since a
/// heartbeat may arrive late; the upgrade steps keep a reset that release applied, or the first after the upgrade,
/// clear of it instead (docs/operations.md, "Going back to an older engine").
@Test(.timeLimit(.minutes(1))) func theSeedCoversTheLastHeartbeatButNotALaterClaim() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  try releaseBeforeDatabase(in: directory.path)
  let heard = Fleet.start
  let heartbeat = try fleet.heartbeat(by: Fleet.mac, issuedAt: heard)
  let claim = try fleet.claim(by: Fleet.mac, issuedAt: heard + 20)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  fleet.clock.advance(by: 20)
  let reset = coordinatorReset(lowered: 3_600, appliedAt: fleet.clock.unixSeconds)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests(), latestClockReset: { reset })
  _ = try await queue.quarantineDatedAhead(after: reset)
  _ = try await queue.submit(
    try fleet.jobSpec(by: Fleet.laptop, schedule: Fleet.defaultSchedule, lifetime: 3600))
  await expectRejection(.signedBeforeReset) { try await queue.heartbeat(heartbeat) }
  // A fresh heartbeat, as the node sends next, so the queue has heard from it since it started.
  _ = try await queue.heartbeat(try fleet.heartbeat(by: Fleet.mac, issuedAt: fleet.clock.unixSeconds))
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer = try await queue.claim(claim) else {
    Issue.record("a copy of a claim signed after the node's last heartbeat draws an offer")
    return
  }
}

/// Each migration is one transaction: one that fails part way leaves nothing of itself, and the upgrade applies in
/// full when retried.
@Test(.timeLimit(.minutes(1))) func anInterruptedRequestFloorMigrationAppliesWhenRetried() async throws {
  let directory = try TemporaryDirectory()
  try releaseBeforeDatabase(in: directory.path)
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 1)
    try database.withConnection { try $0.execute("CREATE TABLE node_request_floors (x INTEGER) STRICT") }
  }
  #expect(throws: (any Error).self) {
    try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  }
  do {
    let database = try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
    let objects = try objects(of: database)
    #expect(!objects.contains("table node_request_high_water"))
    #expect(!objects.contains("request_floor 1"))
    #expect(!objects.contains("queue 10"))
    try database.withConnection { try $0.execute("DROP TABLE node_request_floors") }
  }
  let retried = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(addedByRequestFloors.allSatisfy(try objects(of: retried).contains))
  #expect(try highWater(in: retried).count == 2)
}

/// A node's latest is never lowered nor deleted, and a floor never changes.
@Test(.timeLimit(.minutes(1))) func theRequestFloorTablesRefuseToGoBack() async throws {
  let directory = try TemporaryDirectory()
  try releaseBeforeDatabase(in: directory.path)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  try database.withConnection { connection in
    try connection.execute(
      "INSERT INTO node_request_floors (node_id, reset_hash, issued_at) VALUES ('m', zeroblob(32), 5)")
    for statement: StaticString in [
      "UPDATE node_request_high_water SET issued_at = issued_at - 1",
      "DELETE FROM node_request_high_water",
      "INSERT OR REPLACE INTO node_request_high_water (node_id, issued_at) SELECT node_id, 0 FROM nodes",
      "UPDATE node_request_floors SET issued_at = 6",
      "DELETE FROM node_request_floors",
      "INSERT OR REPLACE INTO node_request_floors (node_id, reset_hash, issued_at) VALUES ('m', zeroblob(32), 6)",
    ] {
      #expect(throws: (any Error).self) { try connection.execute(statement) }
    }
    try connection.execute("UPDATE node_request_high_water SET issued_at = issued_at + 1")
  }
}

/// Going back: the release before refuses the migrated database as written by a newer engine, and a restore of the
/// snapshot taken before the migrations is refused, by either release, since the migrated database holds each node's
/// latest time: the floors a later reset keeps would be taken from less than the coordinator took. The way back is a
/// copy of the state directory taken before the upgrade, which the release before opens with every node it had
/// heard from.
@Test(.timeLimit(.minutes(1))) func goingBackFromTheRequestFloorsIsByACopyOfTheStateDirectory() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  try releaseBeforeDatabase(in: directory.path)
  let copy = try TemporaryDirectory()
  let copied = URL(fileURLWithPath: copy.path).appendingPathComponent("state")
  try FileManager.default.copyItem(at: URL(fileURLWithPath: directory.path), to: copied)
  let migrated: [String]
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
    migrated = try objects(of: database)
  }
  #expect(throws: StorageError.schemaNewerThanEngine(component: "queue", version: 10)) {
    try StateDatabase.open(releaseBefore, in: directory.path, at: Fleet.start + 20)
  }
  let snapshot = try #require(try Snapshots.list(CoordinatorDatabase.kind, in: directory.path).first)
  for (offset, kind) in [releaseBefore, CoordinatorDatabase.kind].enumerated() {
    #expect(throws: StorageError.restoreWouldDropRequestFloors) {
      try Snapshots.restore(
        kind, in: directory.path, snapshot: snapshot, at: Fleet.start + 30 + Int64(offset),
        trust: fleet.fleetTrust)
    }
  }
  let live = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 40)
  #expect(try objects(of: live) == migrated)
  #expect(try highWater(in: live).count == 2)

  let back = try StateDatabase.open(releaseBefore, in: copied.path, at: Fleet.start + 50)
  #expect(try !objects(of: back).contains("table node_request_high_water"))
  #expect(try back.withConnection { try $0.rows("SELECT node_id FROM nodes") { try $0.text(0) } }.count == 2)
}

/// The request floors' migration applies before the queue's, whose migration 10 seeds them.
@Test(.timeLimit(.minutes(1))) func theRequestFloorMigrationAppliesBeforeTheQueues() {
  let components = CoordinatorDatabase.kind.migrations.map(\.component)
  #expect(
    components.firstIndex(of: "request_floor") ?? components.count < components.firstIndex(of: "queue") ?? 0)
}
