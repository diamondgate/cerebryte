import CerebryteStorage

/// The model gateway's database: `gateway.sqlite` in its state directory, with the replay store of the objects it has
/// accepted, its clock mark, the roster chain it holds and its pinned node id.
public enum GatewayDatabase {
  /// "CBGW" in the file header.
  public static let applicationID: Int32 = 0x4342_4757

  /// The clock's migrations come right after the replay store's, as in the worker's database: clock migration 1
  /// seeds the mark from the latest time a migration was applied, which must be one an earlier start applied.
  public static let kind = DatabaseKind(
    name: "gateway", applicationID: applicationID,
    migrations: [
      SQLiteReplayStore.migrations, ClockMarkStore.migrations, RosterStore.migrations, gatewayMigrations,
    ]
    .flatMap { $0 })

  static let gatewayMigrations = [
    // The node id the gateway enrolled as, pinned once: the worker's `node` table, with its guards.
    Migration(
      component: "gateway", version: 1,
      sql: """
        CREATE TABLE node (
          slot       INTEGER PRIMARY KEY CHECK (slot = 1),
          node_id    TEXT    NOT NULL,
          public_key BLOB    NOT NULL,
          pinned_at  INTEGER NOT NULL
        ) STRICT;

        CREATE TRIGGER node_no_update BEFORE UPDATE ON node
        BEGIN SELECT RAISE(ABORT, 'the node id is pinned'); END;

        CREATE TRIGGER node_no_delete BEFORE DELETE ON node
        BEGIN SELECT RAISE(ABORT, 'the node id is pinned'); END;

        CREATE TRIGGER node_no_replace BEFORE INSERT ON node
        WHEN EXISTS (SELECT 1 FROM node)
        BEGIN SELECT RAISE(ABORT, 'the node id is pinned'); END;
        """)
  ]
}
