import Foundation

/// The coordinator's request floors, in its state database with the `request_floor` component (docs/spec/time.md,
/// "Claims and heartbeats signed before a reset"): for each node, the latest `issued_at` of a claim or heartbeat
/// taken from it, and the floor each reset of the coordinator's mark keeps from it. The triggers guard against
/// mistakes, not against a tamperer: a node's latest time is never lowered or dropped, and a floor never changes.
public enum RequestFloorStore {
  public static let migrations = [
    Migration(
      component: "request_floor", version: 1,
      sql: """
        CREATE TABLE node_request_high_water (
          node_id   TEXT    PRIMARY KEY,
          issued_at INTEGER NOT NULL
        ) STRICT, WITHOUT ROWID;

        CREATE TRIGGER node_request_high_water_never_lowered BEFORE UPDATE ON node_request_high_water
        WHEN NEW.node_id IS NOT OLD.node_id OR NEW.issued_at < OLD.issued_at
        BEGIN SELECT RAISE(ABORT, 'node_request_high_water is never lowered'); END;

        CREATE TRIGGER node_request_high_water_no_delete BEFORE DELETE ON node_request_high_water
        BEGIN SELECT RAISE(ABORT, 'node_request_high_water is never lowered'); END;

        CREATE TRIGGER node_request_high_water_no_replace BEFORE INSERT ON node_request_high_water
        WHEN EXISTS (SELECT 1 FROM node_request_high_water WHERE node_id = NEW.node_id)
        BEGIN SELECT RAISE(ABORT, 'node_request_high_water is never lowered'); END;

        CREATE TABLE node_request_floors (
          node_id    TEXT    NOT NULL,
          reset_hash BLOB    NOT NULL CHECK (length(reset_hash) = 32),
          issued_at  INTEGER NOT NULL,
          PRIMARY KEY (node_id, reset_hash)
        ) STRICT, WITHOUT ROWID;

        CREATE TRIGGER node_request_floors_no_update BEFORE UPDATE ON node_request_floors
        BEGIN SELECT RAISE(ABORT, 'node_request_floors is append-only'); END;

        CREATE TRIGGER node_request_floors_no_delete BEFORE DELETE ON node_request_floors
        BEGIN SELECT RAISE(ABORT, 'node_request_floors is append-only'); END;

        CREATE TRIGGER node_request_floors_no_replace BEFORE INSERT ON node_request_floors
        WHEN EXISTS (SELECT 1 FROM node_request_floors WHERE node_id = NEW.node_id AND reset_hash = NEW.reset_hash)
        BEGIN SELECT RAISE(ABORT, 'node_request_floors is append-only'); END;
        """)
  ]

  /// Raises `node`'s latest time to `issuedAt`, never lowering it.
  public static func raise(_ node: String, to issuedAt: Int64, in connection: Connection) throws {
    try connection.run(
      """
      INSERT INTO node_request_high_water (node_id, issued_at) SELECT ?1, ?2
      WHERE NOT EXISTS (SELECT 1 FROM node_request_high_water WHERE node_id = ?1)
      """, .text(node), .integer(issuedAt))
    try connection.run(
      "UPDATE node_request_high_water SET issued_at = ?2 WHERE node_id = ?1 AND issued_at < ?2", .text(node),
      .integer(issuedAt))
  }

  /// The latest `issued_at` of a claim or heartbeat taken from `node`; nil when none was.
  public static func latest(of node: String, in connection: Connection) throws -> Int64? {
    try connection.row("SELECT issued_at FROM node_request_high_water WHERE node_id = ?1", [.text(node)]) {
      try $0.integer(0)
    }
  }

  /// Keeps each node's latest time as its floor for the reset whose content hash is `resetHash`, once: keeping them
  /// again for the same reset changes no floor.
  public static func keepFloors(for resetHash: Data, in connection: Connection) throws {
    try connection.run(
      """
      INSERT INTO node_request_floors (node_id, reset_hash, issued_at)
      SELECT node_id, ?1, issued_at FROM node_request_high_water AS latest
      WHERE NOT EXISTS (
        SELECT 1 FROM node_request_floors WHERE node_id = latest.node_id AND reset_hash = ?1)
      """, .blob(resetHash))
  }

  /// The highest floor any reset keeps for `node`; nil when none does.
  public static func floor(of node: String, in connection: Connection) throws -> Int64? {
    try connection.row("SELECT max(issued_at) FROM node_request_floors WHERE node_id = ?1", [.text(node)]) {
      try $0.optionalInteger(0)
    } ?? nil
  }

  /// The latest times and floors of the database a restore replaces, read before the snapshot is copied over it;
  /// nil when it holds none.
  static func carriable(from connection: Connection) throws -> CarriableRequestFloors? {
    guard try hasTables(connection) else { return nil }
    let carried = CarriableRequestFloors(
      highWater: try connection.rows("SELECT node_id, issued_at FROM node_request_high_water") {
        (node: try $0.text(0), issuedAt: try $0.integer(1))
      },
      floors: try connection.rows("SELECT node_id, reset_hash, issued_at FROM node_request_floors") {
        (node: try $0.text(0), resetHash: try $0.blob(1), issuedAt: try $0.integer(2))
      })
    return carried.highWater.isEmpty && carried.floors.isEmpty ? nil : carried
  }

  /// Carries `live`'s latest times and floors into the restored database, inside the restore's transaction, so a
  /// restore never lowers what a reset refuses: each node keeps the greater latest time, and every floor of either
  /// database is kept.
  static func carry(_ carried: CarriableRequestFloors, into connection: Connection) throws {
    guard try hasTables(connection) else { throw StorageError.restoreWouldDropRequestFloors }
    for latest in carried.highWater { try raise(latest.node, to: latest.issuedAt, in: connection) }
    for floor in carried.floors {
      try connection.run(
        """
        INSERT INTO node_request_floors (node_id, reset_hash, issued_at) SELECT ?1, ?2, ?3
        WHERE NOT EXISTS (SELECT 1 FROM node_request_floors WHERE node_id = ?1 AND reset_hash = ?2)
        """, .text(floor.node), .blob(floor.resetHash), .integer(floor.issuedAt))
    }
  }

  private static func hasTables(_ connection: Connection) throws -> Bool {
    try connection.row(
      "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'node_request_high_water'"
    ) { _ in true } ?? false
  }
}

struct CarriableRequestFloors {
  let highWater: [(node: String, issuedAt: Int64)]
  let floors: [(node: String, resetHash: Data, issuedAt: Int64)]
}
