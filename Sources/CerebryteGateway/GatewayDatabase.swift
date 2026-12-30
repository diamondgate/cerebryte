import CerebryteStorage

/// The model gateway's database: `gateway.sqlite` in its state directory, with the replay store of the objects it has
/// accepted, its clock mark, the roster chain it holds, its pinned node id, the model requests it committed and its
/// usage journal.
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
        """),
    // The model requests the gateway committed, each in the transaction that records its object against replay
    // (ModelRequestRows): its signer and unique id, the content hash a repeat is matched by, its route, the SHA-256
    // digest of the presence key whose signature came with it, null when none came, its reservation in millionths of
    // a USD, `running` until it ends, then its end, one of the ends the gateway gives, and once it ended, its reply's
    // total byte count, null when that was not recorded, as for a request a restart ended. No content and no salt.
    // Only adds, so a database of the release before carries on with every row.
    Migration(
      component: "gateway", version: 2,
      sql: """
        CREATE TABLE model_requests (
          signer       TEXT    NOT NULL,
          unique_id    BLOB    NOT NULL CHECK (length(unique_id) = 16),
          content_hash BLOB    NOT NULL CHECK (length(content_hash) = 32),
          route        TEXT    NOT NULL,
          presence_key BLOB    CHECK (length(presence_key) = 32),
          reservation  INTEGER NOT NULL CHECK (reservation >= 0),
          state        TEXT    NOT NULL CHECK (state IN (
            'running', 'completed', 'canceled', 'abandoned', 'upstream_unreachable', 'upstream_cut',
            'credential_refused', 'reply_too_large', 'grant_ended', 'shutdown')),
          started_at   INTEGER NOT NULL,
          ended_at     INTEGER CHECK ((state = 'running') = (ended_at IS NULL)),
          reply_length INTEGER CHECK (reply_length IS NULL OR (reply_length >= 0 AND state <> 'running')),
          PRIMARY KEY (signer, unique_id)
        ) STRICT, WITHOUT ROWID;

        CREATE INDEX model_requests_by_ended_at ON model_requests (ended_at);
        """),
    // The usage journal (ModelUsageRows): each model request committed, written in the transaction that commits it,
    // by its signer and unique id; its route; its signed object, which holds no salt of the start body's and no byte
    // of the provider request; when it started, and the UTC day and month it counts in, fixed then; its reservation
    // and what it is charged, both in millionths of a USD, `reserved` until it is settled, then how: by the provider's
    // `usage`, the whole `reservation`, or `none`; once settled by a usage the provider reported, the model that
    // answered and the tokens of every attempt; and when it was settled. Kept for `model_usage_retention_months`, never
    // a reserved row let go. The budgets' sums read only the indexes of the signer's days and of the months, which
    // hold every column they read, so none reads a row's object, kept last. Only adds, so a database of the build
    // before carries on with every row; the requests committed before it are in no journal.
    Migration(
      component: "gateway", version: 3,
      sql: """
        CREATE TABLE model_usage (
          signer             TEXT    NOT NULL,
          unique_id          BLOB    NOT NULL CHECK (length(unique_id) = 16),
          route              TEXT    NOT NULL,
          started_at         INTEGER NOT NULL,
          day                TEXT    NOT NULL CHECK (length(day) = 10 AND substr(day, 1, 7) = month),
          month              TEXT    NOT NULL CHECK (length(month) = 7),
          reservation        INTEGER NOT NULL CHECK (reservation >= 0),
          settlement         TEXT    NOT NULL CHECK (settlement IN ('reserved', 'usage', 'reservation', 'none')),
          charged            INTEGER NOT NULL CHECK (charged BETWEEN 0 AND reservation AND CASE settlement
            WHEN 'usage' THEN 1 WHEN 'reservation' THEN charged = reservation ELSE charged = 0 END),
          model              TEXT,
          input_tokens       INTEGER CHECK (input_tokens >= 0),
          output_tokens      INTEGER CHECK (output_tokens >= 0),
          cache_write_tokens INTEGER CHECK (cache_write_tokens >= 0),
          cache_read_tokens  INTEGER CHECK (cache_read_tokens >= 0),
          ended_at           INTEGER CHECK ((settlement = 'reserved') = (ended_at IS NULL)),
          object             BLOB    NOT NULL,
          CHECK ((model IS NULL) = (input_tokens IS NULL) AND (model IS NULL) = (output_tokens IS NULL)
            AND (model IS NULL) = (cache_write_tokens IS NULL) AND (model IS NULL) = (cache_read_tokens IS NULL)),
          PRIMARY KEY (signer, unique_id)
        ) STRICT, WITHOUT ROWID;

        CREATE INDEX model_usage_by_signer_day ON model_usage (signer, day, settlement, reservation, charged);
        CREATE INDEX model_usage_by_month ON model_usage (month, settlement, reservation, charged);
        CREATE INDEX model_usage_by_started_at ON model_usage (started_at);
        """),
    // The journal's days for every device (ModelUsageRows, getModelUsage): an index of the days, which holds every
    // column the sums of a fleet's days read, as the signer's days already do for one device's. Only adds an index,
    // so a database of the build before carries on with every row.
    Migration(
      component: "gateway", version: 4,
      sql: """
        CREATE INDEX model_usage_by_day ON model_usage (day, settlement, reservation, charged);
        """),
  ]
}
