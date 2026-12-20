import CerebryteProtocol
import CerebryteStorage

/// The client's database: `client.sqlite` in its state directory, with the replay store of the rosters and
/// checkpoints it accepted, the roster chain it holds, and the identity it enrolled as.
public enum ClientDatabase {
  /// "CBCL" in the file header.
  public static let applicationID: Int32 = 0x4342_434C

  public static let kind = DatabaseKind(
    name: "client", applicationID: applicationID,
    migrations: SQLiteReplayStore.migrations + RosterStore.migrations + clientMigrations)

  static let clientMigrations = [
    Migration(
      component: "client", version: 1,
      sql: """
        CREATE TABLE identity (
          slot        INTEGER PRIMARY KEY CHECK (slot = 1),
          identity_id TEXT    NOT NULL,
          public_key  BLOB    NOT NULL,
          pinned_at   INTEGER NOT NULL
        ) STRICT;

        CREATE TRIGGER identity_no_update BEFORE UPDATE ON identity
        BEGIN SELECT RAISE(ABORT, 'the identity is pinned'); END;

        CREATE TRIGGER identity_no_delete BEFORE DELETE ON identity
        BEGIN SELECT RAISE(ABORT, 'the identity is pinned'); END;

        CREATE TRIGGER identity_no_replace BEFORE INSERT ON identity
        WHEN EXISTS (SELECT 1 FROM identity)
        BEGIN SELECT RAISE(ABORT, 'the identity is pinned'); END;
        """)
  ]
}
