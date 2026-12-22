import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

/// A database with the request floors and nothing else, then, one release on, a migration of another component.
private let floorsKind = DatabaseKind(
  name: "floors", applicationID: TestKinds.applicationID, migrations: RequestFloorStore.migrations)
private let laterFloorsKind = DatabaseKind(
  name: floorsKind.name, applicationID: floorsKind.applicationID,
  migrations: floorsKind.migrations + [TestKinds.v1])
/// The same database from before the request floors.
private let beforeFloorsKind = DatabaseKind(
  name: floorsKind.name, applicationID: floorsKind.applicationID, migrations: [TestKinds.v1])

private let resetHash = Data(repeating: 1, count: 32)
private let otherResetHash = Data(repeating: 2, count: 32)

@Test(.timeLimit(.minutes(1))) func theRequestFloorMigrationIsAsShipped() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(floorsKind, in: directory.path, at: Fleet.start)
  let checksum = try database.withConnection { connection in
    try connection.row(
      "SELECT lower(hex(checksum)) FROM schema_migrations WHERE component = 'request_floor'"
    ) { try $0.text(0) }
  }
  #expect(checksum == "42c55f505df7f0637ab7402959cf71f1df344939fb2c4d130583e3b12c3292ff")
}

private func highWater(_ database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT node_id || ' ' || issued_at FROM node_request_high_water ORDER BY node_id") {
      try $0.text(0)
    }
  }
}

private func floors(_ database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      """
      SELECT node_id || ' ' || hex(reset_hash) || ' ' || issued_at FROM node_request_floors
      ORDER BY node_id, reset_hash
      """
    ) { try $0.text(0) }
  }
}

/// A node's latest time is only ever raised; each reset keeps it once as the node's floor, which is the highest any
/// reset keeps.
@Test(.timeLimit(.minutes(1))) func aNodesLatestTimeIsOnlyRaisedAndEachResetKeepsItOnce() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(floorsKind, in: directory.path, at: Fleet.start)
  try database.withConnection { connection in
    #expect(try RequestFloorStore.floor(of: "mac-1", in: connection) == nil)
    #expect(try RequestFloorStore.latest(of: "mac-1", in: connection) == nil)
    try RequestFloorStore.raise("mac-1", to: 100, in: connection)
    try RequestFloorStore.raise("mac-1", to: 90, in: connection)
    #expect(try RequestFloorStore.latest(of: "mac-1", in: connection) == 100)
    try RequestFloorStore.raise("mac-2", to: 50, in: connection)
    try RequestFloorStore.keepFloors(for: resetHash, in: connection)
    try RequestFloorStore.raise("mac-1", to: 120, in: connection)
    try RequestFloorStore.keepFloors(for: resetHash, in: connection)
    #expect(try RequestFloorStore.floor(of: "mac-1", in: connection) == 100)
    try RequestFloorStore.keepFloors(for: otherResetHash, in: connection)
    #expect(try RequestFloorStore.floor(of: "mac-1", in: connection) == 120)
    #expect(try RequestFloorStore.floor(of: "mac-2", in: connection) == 50)
    #expect(try RequestFloorStore.floor(of: "mac-3", in: connection) == nil)
  }
  #expect(try highWater(database) == ["mac-1 120", "mac-2 50"])
  #expect(try floors(database).count == 4)
}

/// A restore keeps each node's greater latest time and every floor of either database, whichever is newer.
@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheGreaterLatestTimeAndEveryFloor() throws {
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(floorsKind, in: directory.path, at: Fleet.start)
    try database.withConnection { connection in
      try RequestFloorStore.raise("mac-1", to: 100, in: connection)
      try RequestFloorStore.raise("mac-2", to: 300, in: connection)
      try RequestFloorStore.keepFloors(for: resetHash, in: connection)
    }
  }
  do {
    let database = try StateDatabase.open(laterFloorsKind, in: directory.path, at: Fleet.start + 10)
    try database.withConnection { connection in
      try RequestFloorStore.raise("mac-1", to: 200, in: connection)
      try RequestFloorStore.raise("mac-3", to: 10, in: connection)
      try RequestFloorStore.keepFloors(for: otherResetHash, in: connection)
    }
  }
  let live = try highWater(StateDatabase.open(laterFloorsKind, in: directory.path, at: Fleet.start + 20))
  let liveFloors = try floors(StateDatabase.open(laterFloorsKind, in: directory.path, at: Fleet.start + 20))
  _ = try Snapshots.restore(laterFloorsKind, in: directory.path, snapshot: nil, at: Fleet.start + 30)
  let restored = try StateDatabase.open(laterFloorsKind, in: directory.path, at: Fleet.start + 40)
  #expect(try highWater(restored) == live)
  #expect(try floors(restored) == liveFloors)
  #expect(live == ["mac-1 200", "mac-2 300", "mac-3 10"])
  #expect(liveFloors.count == 5)
}

/// A snapshot from before the request floors cannot replace a database that holds any, which would lose them; the
/// database is left as it was. One that holds none is replaced.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aRestoreThatWouldDropTheRequestFloorsIsRefused(holdsAny: Bool) throws {
  let directory = try TemporaryDirectory()
  do { _ = try StateDatabase.open(beforeFloorsKind, in: directory.path, at: Fleet.start) }
  let snapshot: String
  do {
    let database = try StateDatabase.open(laterFloorsKind, in: directory.path, at: Fleet.start + 10)
    snapshot = try #require(try Snapshots.list(laterFloorsKind, in: directory.path).first)
    if holdsAny { try database.withConnection { try RequestFloorStore.raise("mac-1", to: 100, in: $0) } }
  }
  if holdsAny {
    #expect(throws: StorageError.restoreWouldDropRequestFloors) {
      try Snapshots.restore(laterFloorsKind, in: directory.path, snapshot: snapshot, at: Fleet.start + 20)
    }
    let live = try StateDatabase.open(laterFloorsKind, in: directory.path, at: Fleet.start + 30)
    #expect(try highWater(live) == ["mac-1 100"])
  } else {
    _ = try Snapshots.restore(laterFloorsKind, in: directory.path, snapshot: snapshot, at: Fleet.start + 20)
  }
}
