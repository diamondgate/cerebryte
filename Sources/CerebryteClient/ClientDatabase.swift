import CerebryteProtocol
import CerebryteStorage

/// The client's database: `client.sqlite` in its state directory, with the replay store of the rosters and
/// checkpoints it accepted, the roster chain it holds, the identity it enrolled as, and the job specs it submitted.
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
        """),
    // The job specs the client signed and submitted, by job id, the spec's content hash (``SubmittedJobs``).
    Migration(
      component: "client", version: 2,
      sql: """
        CREATE TABLE submitted_jobs (
          job_id      TEXT    PRIMARY KEY CHECK (length(job_id) = 64),
          job_spec    BLOB    NOT NULL,
          recorded_at INTEGER NOT NULL
        ) STRICT;
        """),
    // Each record's last running second, NULL for never (``SubmittedJobs/lastRunningSecond(of:)``), and the index
    // pruning reads, oldest first. A record made before it has none until pruning fills it in from the spec, which
    // SQL cannot read: such records are listed in `submitted_jobs_unfilled` meanwhile.
    Migration(
      component: "client", version: 3,
      sql: """
        ALTER TABLE submitted_jobs ADD COLUMN runnable_until INTEGER;

        CREATE INDEX submitted_jobs_by_recorded_at ON submitted_jobs (recorded_at, job_id, runnable_until);

        CREATE TABLE submitted_jobs_unfilled (
          job_id TEXT PRIMARY KEY CHECK (length(job_id) = 64)
        ) STRICT;

        INSERT INTO submitted_jobs_unfilled (job_id) SELECT job_id FROM submitted_jobs;
        """),
  ]
}
