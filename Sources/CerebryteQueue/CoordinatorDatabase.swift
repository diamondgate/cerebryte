import CerebryteProtocol
import CerebryteStorage

/// The coordinator's database: `coordinator.sqlite` in its state directory, with the job queue, the replay
/// store of the objects it has accepted, the roster chain, the nodes' prekeys, the coordinator's own identity and
/// its clock mark.
public enum CoordinatorDatabase {
  /// "CBCO" in the file header.
  public static let applicationID: Int32 = 0x4342_434F

  /// The clock's migrations come before the queue's: clock migration 1 seeds the mark from the latest time a
  /// migration was applied, which must be one an earlier start applied, never queue 8, which ships with it. The
  /// request floors' come before the queue's too: queue migration 10 seeds them.
  public static let kind = DatabaseKind(
    name: "coordinator", applicationID: applicationID,
    migrations: [
      SQLiteReplayStore.migrations, ClockMarkStore.migrations, RequestFloorStore.migrations, queueMigrations,
      RosterStore.migrations,
    ]
    .flatMap { $0 },
    replayHolds: replayHolds, carriesRosters: true)

  /// What a restore must keep spent: every replay record still held, and the (submitter, unique id) of each
  /// job whose spec has not expired, in case its replay record is gone.
  @Sendable static func replayHolds(in connection: Connection, at now: Int64) throws -> [ReplayHold] {
    var holds = try SQLiteReplayStore.holds(in: connection, at: now)
    let hasJobs = try connection.row("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'jobs'") {
      _ in true
    }
    guard hasJobs == true else { return holds }
    // Filtered here rather than in SQL, so the bound comes from the freshness check itself.
    holds += try connection.rows("SELECT submitter, unique_id, expires_at FROM jobs") { row in
      ReplayHold(
        signer: SignerReference.rosterKey(try row.text(0)).wireEncoding, uniqueID: try row.blob(1),
        retainUntil: SignedObjectHeader.lastFreshSecond(expiringAt: try row.integer(2)))
    }.filter { $0.retainUntil >= now }
    return holds
  }

  static let queueMigrations = [
    // Edited once, in place, before any deployment: see docs/operations.md#going-back-to-an-older-engine.
    Migration(
      component: "queue", version: 1,
      sql: """
        CREATE TABLE jobs (
          job_id                 BLOB    PRIMARY KEY CHECK (length(job_id) = 32),
          submitter              TEXT    NOT NULL,
          unique_id              BLOB    NOT NULL CHECK (length(unique_id) = 16),
          spec                   BLOB    NOT NULL,
          job_class              TEXT    NOT NULL,
          band                   TEXT    NOT NULL
                                 CHECK (band IN ('urgent', 'interactive', 'ci', 'batch', 'background')),
          node_labels            TEXT    NOT NULL,
          memory_bytes           INTEGER NOT NULL CHECK (memory_bytes > 0),
          cpu_millis             INTEGER NOT NULL CHECK (cpu_millis >= 0),
          gpus                   INTEGER NOT NULL CHECK (gpus BETWEEN 0 AND 1),
          macos_vm_slots         INTEGER NOT NULL CHECK (macos_vm_slots BETWEEN 0 AND 2),
          retry_safety           TEXT    NOT NULL
                                 CHECK (retry_safety IN ('idempotent', 'side_effects', 'checkpointed')),
          max_runtime_seconds    INTEGER NOT NULL CHECK (max_runtime_seconds > 0),
          issued_at              INTEGER NOT NULL,
          expires_at             INTEGER NOT NULL CHECK (expires_at > issued_at),
          submitted_at           INTEGER NOT NULL,
          roster_version         INTEGER NOT NULL CHECK (roster_version >= 0),
          not_before             INTEGER NOT NULL,
          state                  TEXT    NOT NULL CHECK (state IN ('queued', 'assigned', 'running',
                                   'cancel_requested', 'succeeded', 'failed', 'canceled', 'expired',
                                   'outcome_unknown')),
          state_reason           TEXT    NOT NULL,
          infrastructure_retries INTEGER NOT NULL CHECK (infrastructure_retries >= 0),
          cancel_object          BLOB,
          UNIQUE (submitter, unique_id)
        ) STRICT;
        CREATE INDEX jobs_by_state ON jobs (state, not_before);
        CREATE INDEX jobs_by_submitter ON jobs (submitter, state);
        CREATE INDEX jobs_by_submission ON jobs (submitter, submitted_at, job_id);

        CREATE TABLE attempts (
          job_id           BLOB    NOT NULL REFERENCES jobs (job_id) ON DELETE RESTRICT,
          number           INTEGER NOT NULL CHECK (number > 0),
          node_id          TEXT    NOT NULL,
          claim_unique_id  BLOB    NOT NULL CHECK (length(claim_unique_id) = 16),
          state            TEXT    NOT NULL CHECK (state IN ('offered', 'running', 'succeeded', 'failed',
                                     'canceled', 'abandoned', 'refused', 'lost')),
          offered_at       INTEGER NOT NULL,
          offer_expires_at INTEGER NOT NULL,
          started_at       INTEGER,
          ended_at         INTEGER,
          end_reason       TEXT,
          result_object    BLOB,
          PRIMARY KEY (job_id, number),
          UNIQUE (node_id, claim_unique_id)
        ) STRICT;
        CREATE UNIQUE INDEX attempts_one_live_per_job ON attempts (job_id) WHERE state IN ('offered', 'running');
        CREATE INDEX attempts_by_node ON attempts (node_id, state);

        CREATE TABLE nodes (
          node_id                    TEXT    PRIMARY KEY,
          last_heartbeat_issued_at   INTEGER NOT NULL,
          last_heartbeat_received_at INTEGER NOT NULL,
          memory_bytes               INTEGER NOT NULL CHECK (memory_bytes >= 0),
          cpu_millis                 INTEGER NOT NULL CHECK (cpu_millis >= 0),
          gpus                       INTEGER NOT NULL CHECK (gpus BETWEEN 0 AND 1),
          macos_vm_slots             INTEGER NOT NULL CHECK (macos_vm_slots BETWEEN 0 AND 2),
          liveness                   TEXT    NOT NULL CHECK (liveness IN ('alive', 'suspect', 'lost'))
        ) STRICT;

        CREATE TABLE job_refusals (
          job_id     BLOB    NOT NULL REFERENCES jobs (job_id) ON DELETE RESTRICT,
          node_id    TEXT    NOT NULL,
          refused_at INTEGER NOT NULL,
          PRIMARY KEY (job_id, node_id)
        ) STRICT, WITHOUT ROWID;

        CREATE TABLE job_events (
          job_id     BLOB    NOT NULL REFERENCES jobs (job_id) ON DELETE RESTRICT,
          sequence   INTEGER NOT NULL CHECK (sequence > 0),
          at         INTEGER NOT NULL,
          from_state TEXT,
          to_state   TEXT    NOT NULL,
          attempt    INTEGER,
          node_id    TEXT,
          reason     TEXT    NOT NULL,
          PRIMARY KEY (job_id, sequence)
        ) STRICT, WITHOUT ROWID;

        CREATE TRIGGER jobs_terminal_states_are_final BEFORE UPDATE ON jobs
        WHEN OLD.state IN ('succeeded', 'failed', 'canceled', 'expired')
        BEGIN SELECT RAISE(ABORT, 'a job in a terminal state never changes'); END;

        CREATE TRIGGER attempts_ended_are_final BEFORE UPDATE ON attempts
        WHEN OLD.state NOT IN ('offered', 'running') AND NOT (
          OLD.state = 'lost' AND OLD.result_object IS NULL AND NEW.result_object IS NOT NULL
          AND NEW.job_id IS OLD.job_id AND NEW.number IS OLD.number AND NEW.node_id IS OLD.node_id
          AND NEW.claim_unique_id IS OLD.claim_unique_id AND NEW.state IS OLD.state
          AND NEW.offered_at IS OLD.offered_at AND NEW.offer_expires_at IS OLD.offer_expires_at
          AND NEW.started_at IS OLD.started_at AND NEW.ended_at IS OLD.ended_at
          AND NEW.end_reason IS OLD.end_reason)
        BEGIN SELECT RAISE(ABORT, 'an ended attempt never changes'); END;

        CREATE TRIGGER job_events_no_update BEFORE UPDATE ON job_events
        BEGIN SELECT RAISE(ABORT, 'job_events is append-only'); END;

        CREATE TRIGGER job_events_no_delete BEFORE DELETE ON job_events
        BEGIN SELECT RAISE(ABORT, 'job_events is append-only'); END;

        CREATE TABLE node_events (
          node_id TEXT    NOT NULL,
          job_id  BLOB    NOT NULL CHECK (length(job_id) = 32),
          attempt INTEGER NOT NULL,
          reason  TEXT    NOT NULL,
          at      INTEGER NOT NULL,
          PRIMARY KEY (node_id, job_id, attempt, reason)
        ) STRICT, WITHOUT ROWID;

        CREATE TRIGGER node_events_no_update BEFORE UPDATE ON node_events
        BEGIN SELECT RAISE(ABORT, 'node_events is append-only'); END;

        CREATE TRIGGER node_events_no_delete BEFORE DELETE ON node_events
        BEGIN SELECT RAISE(ABORT, 'node_events is append-only'); END;

        CREATE TABLE development_key_acceptances (
          signer      TEXT    NOT NULL,
          unique_id   BLOB    NOT NULL CHECK (length(unique_id) = 16),
          object_type TEXT    NOT NULL,
          at          INTEGER NOT NULL,
          PRIMARY KEY (signer, unique_id)
        ) STRICT, WITHOUT ROWID;

        CREATE TRIGGER development_key_acceptances_no_update BEFORE UPDATE ON development_key_acceptances
        BEGIN SELECT RAISE(ABORT, 'development_key_acceptances is append-only'); END;

        CREATE TRIGGER development_key_acceptances_no_delete BEFORE DELETE ON development_key_acceptances
        BEGIN SELECT RAISE(ABORT, 'development_key_acceptances is append-only'); END;
        """),
    // Development-key acceptances are kept 14 days (docs/data-lifecycle.md), then pruned. Both this trigger
    // and the pruning statement read SQLite's clock, so they always agree on the cut-off.
    Migration(
      component: "queue", version: 2,
      sql: """
        DROP TRIGGER development_key_acceptances_no_delete;

        CREATE INDEX development_key_acceptances_by_time ON development_key_acceptances (at);

        CREATE TRIGGER development_key_acceptances_kept_14_days BEFORE DELETE ON development_key_acceptances
        WHEN OLD.at >= CAST(strftime('%s', 'now') AS INTEGER) - 1209600
        BEGIN SELECT RAISE(ABORT, 'development_key_acceptances are kept for 14 days'); END;
        """),
    // Signed queue tuning (docs/spec/job-queue.md, "Tunable values"): every tuning applied, chained, and every
    // change to the policy in force. Both are kept for the life of the database.
    Migration(
      component: "queue", version: 3,
      sql: """
        CREATE TABLE scheduling_tunings (
          sequence       INTEGER PRIMARY KEY CHECK (sequence > 0),
          content_hash   BLOB    NOT NULL UNIQUE CHECK (length(content_hash) = 32),
          previous_hash  BLOB    CHECK (previous_hash IS NULL OR length(previous_hash) = 32),
          signer         TEXT    NOT NULL,
          unique_id      BLOB    NOT NULL CHECK (length(unique_id) = 16),
          roster_version INTEGER NOT NULL CHECK (roster_version >= 0),
          object         BLOB    NOT NULL,
          applied_at     INTEGER NOT NULL
        ) STRICT;

        CREATE TRIGGER scheduling_tunings_chain BEFORE INSERT ON scheduling_tunings
        WHEN NEW.previous_hash IS NOT
          (SELECT content_hash FROM scheduling_tunings ORDER BY sequence DESC LIMIT 1)
        BEGIN SELECT RAISE(ABORT, 'a tuning replaces the current tuning'); END;

        CREATE TRIGGER scheduling_tunings_no_update BEFORE UPDATE ON scheduling_tunings
        BEGIN SELECT RAISE(ABORT, 'scheduling_tunings is append-only'); END;

        CREATE TRIGGER scheduling_tunings_no_delete BEFORE DELETE ON scheduling_tunings
        BEGIN SELECT RAISE(ABORT, 'scheduling_tunings is append-only'); END;

        CREATE TABLE scheduling_policy_events (
          sequence       INTEGER PRIMARY KEY CHECK (sequence > 0),
          at             INTEGER NOT NULL,
          reason         TEXT    NOT NULL
            CHECK (reason IN ('baseline', 'bounds_recorded', 'tuning_applied', 'bounds_clamped',
                              'bounds_widened', 'tuning_pinned_by_roster', 'engine_default_changed')),
          roster_version INTEGER NOT NULL CHECK (roster_version >= 0),
          tuning_hash    BLOB    CHECK (tuning_hash IS NULL OR length(tuning_hash) = 32),
          setting        TEXT,
          old_value      TEXT,
          new_value      TEXT,
          effective      TEXT    NOT NULL,
          bounds         TEXT,
          CHECK ((reason IN ('baseline', 'bounds_recorded', 'tuning_applied')) = (setting IS NULL)),
          CHECK (reason <> 'tuning_applied' OR tuning_hash IS NOT NULL),
          CHECK ((setting IS NULL) = (old_value IS NULL) AND (setting IS NULL) = (new_value IS NULL))
        ) STRICT;

        CREATE TRIGGER scheduling_policy_events_no_update BEFORE UPDATE ON scheduling_policy_events
        BEGIN SELECT RAISE(ABORT, 'scheduling_policy_events is append-only'); END;

        CREATE TRIGGER scheduling_policy_events_no_delete BEFORE DELETE ON scheduling_policy_events
        BEGIN SELECT RAISE(ABORT, 'scheduling_policy_events is append-only'); END;
        """),
    // Payload sealing (docs/spec/sealed-box.md): the nodes each job is sealed to, read from its box's header at
    // submit and kept with the job, and the newest prekey each node published. Prekeys are public: the private
    // halves never leave their nodes.
    Migration(
      component: "queue", version: 4,
      sql: """
        CREATE TABLE job_recipients (
          job_id    BLOB NOT NULL REFERENCES jobs (job_id) ON DELETE RESTRICT,
          node_id   TEXT NOT NULL,
          prekey_id BLOB NOT NULL CHECK (length(prekey_id) = 16),
          PRIMARY KEY (job_id, node_id)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX job_recipients_by_node ON job_recipients (node_id, job_id);

        CREATE TRIGGER job_recipients_no_update BEFORE UPDATE ON job_recipients
        BEGIN SELECT RAISE(ABORT, 'job_recipients never change'); END;

        CREATE TABLE node_prekeys (
          node_id    TEXT    PRIMARY KEY,
          prekey_id  BLOB    NOT NULL CHECK (length(prekey_id) = 16),
          issued_at  INTEGER NOT NULL,
          expires_at INTEGER NOT NULL CHECK (expires_at > issued_at),
          epoch      INTEGER NOT NULL CHECK (epoch >= 0),
          object     BLOB    NOT NULL
        ) STRICT;
        """),
    // Enrollment routing (docs/spec/enrollment.md, "Routing"): the authority's newest enrollment prekey, the request
    // slots its token announcements opened, and each request a device sent with the authority's response once
    // stored. The coordinator opens none of them; each is swept once it expires.
    Migration(
      component: "queue", version: 5,
      sql: """
        CREATE TABLE enrollment_prekey (
          slot       INTEGER PRIMARY KEY CHECK (slot = 1),
          authority  TEXT    NOT NULL,
          prekey_id  BLOB    NOT NULL CHECK (length(prekey_id) = 16),
          issued_at  INTEGER NOT NULL,
          expires_at INTEGER NOT NULL CHECK (expires_at > issued_at),
          epoch      INTEGER NOT NULL CHECK (epoch >= 0),
          object     BLOB    NOT NULL
        ) STRICT;

        CREATE TABLE enrollment_tokens (
          token_id   BLOB    PRIMARY KEY CHECK (length(token_id) = 16),
          opened_at  INTEGER NOT NULL,
          expires_at INTEGER NOT NULL
        ) STRICT;

        CREATE TABLE enrollment_requests (
          request_id          BLOB    PRIMARY KEY CHECK (length(request_id) = 16),
          token_id            BLOB    NOT NULL UNIQUE CHECK (length(token_id) = 16),
          envelope            BLOB    NOT NULL CHECK (length(envelope) <= 65536),
          received_at         INTEGER NOT NULL,
          expires_at          INTEGER NOT NULL,
          response            BLOB,
          response_expires_at INTEGER,
          CHECK ((response IS NULL) = (response_expires_at IS NULL))
        ) STRICT;
        CREATE INDEX enrollment_requests_by_receipt ON enrollment_requests (received_at, request_id);

        CREATE TRIGGER enrollment_requests_keep_their_envelope BEFORE UPDATE ON enrollment_requests
        WHEN NEW.request_id IS NOT OLD.request_id OR NEW.token_id IS NOT OLD.token_id
          OR NEW.envelope IS NOT OLD.envelope OR NEW.received_at IS NOT OLD.received_at
          OR NEW.expires_at IS NOT OLD.expires_at OR OLD.response IS NOT NULL
        BEGIN SELECT RAISE(ABORT, 'an enrollment request changes only to take its response'); END;
        """),
    // The coordinator's own identity (docs/spec/enrollment.md, "The coordinator"): the node id its enrollment pinned,
    // with the public key it made and the request that enrolled it. Pinned once; nothing replaces it. An insert that
    // would replace it is refused before it starts: a replace deletes the row without firing a delete trigger.
    Migration(
      component: "queue", version: 6,
      sql: """
        CREATE TABLE coordinator_identity (
          slot       INTEGER PRIMARY KEY CHECK (slot = 1),
          node_id    TEXT    NOT NULL,
          public_key BLOB    NOT NULL,
          request_id BLOB    NOT NULL CHECK (length(request_id) = 16),
          pinned_at  INTEGER NOT NULL
        ) STRICT;

        CREATE TRIGGER coordinator_identity_no_update BEFORE UPDATE ON coordinator_identity
        BEGIN SELECT RAISE(ABORT, 'the coordinator identity is pinned'); END;

        CREATE TRIGGER coordinator_identity_no_delete BEFORE DELETE ON coordinator_identity
        BEGIN SELECT RAISE(ABORT, 'the coordinator identity is pinned'); END;

        CREATE TRIGGER coordinator_identity_no_replace BEFORE INSERT ON coordinator_identity
        WHEN EXISTS (SELECT 1 FROM coordinator_identity)
        BEGIN SELECT RAISE(ABORT, 'the coordinator identity is pinned'); END;
        """),
    // The append-only logs refuse a replace too, as the coordinator's identity does: a replace deletes the row it
    // conflicts with, on any of the table's keys, without firing a delete trigger.
    Migration(
      component: "queue", version: 7,
      sql: """
        CREATE TRIGGER job_events_no_replace BEFORE INSERT ON job_events
        WHEN EXISTS (SELECT 1 FROM job_events WHERE job_id = NEW.job_id AND sequence = NEW.sequence)
        BEGIN SELECT RAISE(ABORT, 'job_events is append-only'); END;

        CREATE TRIGGER node_events_no_replace BEFORE INSERT ON node_events
        WHEN EXISTS (SELECT 1 FROM node_events WHERE node_id = NEW.node_id AND job_id = NEW.job_id
          AND attempt = NEW.attempt AND reason = NEW.reason)
        BEGIN SELECT RAISE(ABORT, 'node_events is append-only'); END;

        CREATE TRIGGER development_key_acceptances_no_replace BEFORE INSERT ON development_key_acceptances
        WHEN EXISTS (SELECT 1 FROM development_key_acceptances WHERE signer = NEW.signer
          AND unique_id = NEW.unique_id)
        BEGIN SELECT RAISE(ABORT, 'development_key_acceptances is append-only'); END;

        CREATE TRIGGER scheduling_tunings_no_replace BEFORE INSERT ON scheduling_tunings
        WHEN EXISTS (SELECT 1 FROM scheduling_tunings WHERE sequence = NEW.sequence)
          OR EXISTS (SELECT 1 FROM scheduling_tunings WHERE content_hash = NEW.content_hash)
        BEGIN SELECT RAISE(ABORT, 'scheduling_tunings is append-only'); END;

        CREATE TRIGGER scheduling_policy_events_no_replace BEFORE INSERT ON scheduling_policy_events
        WHEN EXISTS (SELECT 1 FROM scheduling_policy_events WHERE sequence = NEW.sequence)
        BEGIN SELECT RAISE(ABORT, 'scheduling_policy_events is append-only'); END;
        """),
    // The guarded seconds the coordinator refused new work while an attempt ran (docs/spec/time.md, "In the
    // coordinator and the worker"), by which its runtime deadline is pushed out.
    Migration(
      component: "queue", version: 8,
      sql: """
        ALTER TABLE attempts ADD COLUMN refused_seconds INTEGER NOT NULL DEFAULT 0 CHECK (refused_seconds >= 0);
        """),
    // The `clock-reset` objects held for other nodes' heartbeat answers, and for each the heartbeat that first
    // reported its node no longer holds the mark it replaces (docs/spec/time.md, "Reset"). Both append-only: a
    // reset is never taken back, and once reported it is never relayed again.
    Migration(
      component: "queue", version: 9,
      sql: """
        CREATE TABLE clock_resets (
          content_hash        BLOB    PRIMARY KEY CHECK (length(content_hash) = 32),
          node_id             TEXT    NOT NULL,
          replaces_high_water INTEGER NOT NULL,
          issued_at           INTEGER NOT NULL,
          expires_at          INTEGER NOT NULL,
          object              BLOB    NOT NULL,
          received_at         INTEGER NOT NULL
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX clock_resets_by_node ON clock_resets (node_id, issued_at);

        CREATE TRIGGER clock_resets_no_update BEFORE UPDATE ON clock_resets
        BEGIN SELECT RAISE(ABORT, 'clock_resets is append-only'); END;

        CREATE TRIGGER clock_resets_no_delete BEFORE DELETE ON clock_resets
        BEGIN SELECT RAISE(ABORT, 'clock_resets is append-only'); END;

        CREATE TRIGGER clock_resets_no_replace BEFORE INSERT ON clock_resets
        WHEN EXISTS (SELECT 1 FROM clock_resets WHERE content_hash = NEW.content_hash)
        BEGIN SELECT RAISE(ABORT, 'clock_resets is append-only'); END;

        CREATE TABLE clock_reset_reports (
          content_hash        BLOB    PRIMARY KEY REFERENCES clock_resets (content_hash),
          reported_high_water INTEGER NOT NULL,
          heartbeat_issued_at INTEGER NOT NULL,
          received_at         INTEGER NOT NULL
        ) STRICT, WITHOUT ROWID;

        CREATE TRIGGER clock_reset_reports_no_update BEFORE UPDATE ON clock_reset_reports
        BEGIN SELECT RAISE(ABORT, 'clock_reset_reports is append-only'); END;

        CREATE TRIGGER clock_reset_reports_no_delete BEFORE DELETE ON clock_reset_reports
        BEGIN SELECT RAISE(ABORT, 'clock_reset_reports is append-only'); END;

        CREATE TRIGGER clock_reset_reports_no_replace BEFORE INSERT ON clock_reset_reports
        WHEN EXISTS (SELECT 1 FROM clock_reset_reports WHERE content_hash = NEW.content_hash)
        BEGIN SELECT RAISE(ABORT, 'clock_reset_reports is append-only'); END;
        """),
    // Each node's latest time starts from its last heartbeat (docs/spec/time.md, "Claims and heartbeats signed
    // before a reset").
    Migration(
      component: "queue", version: 10,
      sql: """
        INSERT INTO node_request_high_water (node_id, issued_at)
        SELECT node_id, last_heartbeat_issued_at FROM nodes
        WHERE node_id NOT IN (SELECT node_id FROM node_request_high_water);
        """),
    // The tables that guard only some of their updates refuse a replace too, on each key and the rowid, and an
    // update that gives a row a key another row holds: either deletes that other row without firing a trigger, past
    // the guard on its updates. An attempt's key includes its job's one live attempt. An enrollment request's
    // update guard already refuses a change to its ids, so only its rowid needs one; a recipient is never updated.
    // The insert guards test `NEW.rowid` to refuse a replace on the rowid. When an insert gives no rowid, SQLite's
    // docs leave `NEW.rowid` in a BEFORE INSERT trigger undefined; in practice it is -1 (checked on 3.37.2, 3.45.1,
    // 3.54.0 and 3.55.0, and pinned by a test). A different value could only refuse legitimate inserts, failing
    // loud, and never let a replace through. A row stored at rowid -1 would block every later insert into its table.
    Migration(
      component: "queue", version: 11,
      sql: """
        CREATE TRIGGER jobs_no_replacing_update BEFORE UPDATE ON jobs
        WHEN EXISTS (SELECT 1 FROM jobs WHERE job_id = NEW.job_id AND rowid IS NOT OLD.rowid)
          OR EXISTS (SELECT 1 FROM jobs WHERE submitter = NEW.submitter AND unique_id = NEW.unique_id
            AND rowid IS NOT OLD.rowid)
          OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid)
        BEGIN SELECT RAISE(ABORT, 'a job is never replaced'); END;

        CREATE TRIGGER jobs_no_replace BEFORE INSERT ON jobs
        WHEN EXISTS (SELECT 1 FROM jobs WHERE job_id = NEW.job_id)
          OR EXISTS (SELECT 1 FROM jobs WHERE submitter = NEW.submitter AND unique_id = NEW.unique_id)
          OR EXISTS (SELECT 1 FROM jobs WHERE rowid = NEW.rowid)
        BEGIN SELECT RAISE(ABORT, 'a job is never replaced'); END;

        CREATE TRIGGER attempts_no_replacing_update BEFORE UPDATE ON attempts
        WHEN EXISTS (SELECT 1 FROM attempts WHERE job_id = NEW.job_id AND number = NEW.number
            AND rowid IS NOT OLD.rowid)
          OR EXISTS (SELECT 1 FROM attempts WHERE node_id = NEW.node_id AND claim_unique_id = NEW.claim_unique_id
            AND rowid IS NOT OLD.rowid)
          OR EXISTS (SELECT 1 FROM attempts WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid)
          OR (NEW.state IN ('offered', 'running') AND EXISTS (SELECT 1 FROM attempts WHERE job_id = NEW.job_id
            AND state IN ('offered', 'running') AND rowid IS NOT OLD.rowid))
        BEGIN SELECT RAISE(ABORT, 'an attempt is never replaced'); END;

        CREATE TRIGGER attempts_no_replace BEFORE INSERT ON attempts
        WHEN EXISTS (SELECT 1 FROM attempts WHERE job_id = NEW.job_id AND number = NEW.number)
          OR EXISTS (SELECT 1 FROM attempts WHERE node_id = NEW.node_id AND claim_unique_id = NEW.claim_unique_id)
          OR EXISTS (SELECT 1 FROM attempts WHERE rowid = NEW.rowid)
          OR (NEW.state IN ('offered', 'running') AND EXISTS (SELECT 1 FROM attempts WHERE job_id = NEW.job_id
            AND state IN ('offered', 'running')))
        BEGIN SELECT RAISE(ABORT, 'an attempt is never replaced'); END;

        CREATE TRIGGER job_recipients_no_replace BEFORE INSERT ON job_recipients
        WHEN EXISTS (SELECT 1 FROM job_recipients WHERE job_id = NEW.job_id AND node_id = NEW.node_id)
        BEGIN SELECT RAISE(ABORT, 'job_recipients never change'); END;

        CREATE TRIGGER enrollment_requests_no_replacing_update BEFORE UPDATE ON enrollment_requests
        WHEN EXISTS (SELECT 1 FROM enrollment_requests WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid)
        BEGIN SELECT RAISE(ABORT, 'an enrollment request is never replaced'); END;

        CREATE TRIGGER enrollment_requests_no_replace BEFORE INSERT ON enrollment_requests
        WHEN EXISTS (SELECT 1 FROM enrollment_requests WHERE request_id = NEW.request_id)
          OR EXISTS (SELECT 1 FROM enrollment_requests WHERE token_id = NEW.token_id)
          OR EXISTS (SELECT 1 FROM enrollment_requests WHERE rowid = NEW.rowid)
        BEGIN SELECT RAISE(ABORT, 'an enrollment request is never replaced'); END;
        """),
    // The newest `relay-admission` the vault signed for the current roster (docs/spec/relay.md, "Admission"), exact
    // bytes: one slot, replaced by each newer record, emptied when a newer roster is adopted. The columns repeat its
    // header and content hash, and are checked against its bytes at every start.
    Migration(
      component: "queue", version: 12,
      sql: """
        CREATE TABLE relay_admission (
          slot           INTEGER PRIMARY KEY CHECK (slot = 1),
          roster_version INTEGER NOT NULL CHECK (roster_version > 0),
          issued_at      INTEGER NOT NULL,
          expires_at     INTEGER NOT NULL CHECK (expires_at > issued_at),
          content_hash   BLOB    NOT NULL CHECK (length(content_hash) = 32),
          object         BLOB    NOT NULL,
          received_at    INTEGER NOT NULL
        ) STRICT;
        """),
  ]
}
