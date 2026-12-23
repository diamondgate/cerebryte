import CerebryteProtocol
import CerebryteStorage

/// The worker's database: `worker.sqlite` in its state directory, with the replay store of the objects it has
/// accepted, the roster chain it holds, its pinned node id, the attempts it admitted, the results it has still to
/// deliver, its own event log and its clock mark.
public enum WorkerDatabase {
  /// "CBWK" in the file header.
  public static let applicationID: Int32 = 0x4342_574B

  /// The clock's migrations come right after the replay store's: clock migration 1 seeds the mark from the latest
  /// time a migration was applied, which must be one an earlier start applied, never one the same upgrade brings.
  public static let kind = DatabaseKind(
    name: "worker", applicationID: applicationID,
    migrations: [
      SQLiteReplayStore.migrations, ClockMarkStore.migrations, RosterStore.migrations, workerMigrations,
    ]
    .flatMap { $0 })

  static let workerMigrations = [
    // Edited once, in place, before any deployment: see docs/operations.md#going-back-to-an-older-engine.
    Migration(
      component: "worker", version: 1,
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

        CREATE TABLE attempts (
          job_id              BLOB    NOT NULL CHECK (length(job_id) = 32),
          attempt             INTEGER NOT NULL CHECK (attempt > 0),
          spec                BLOB    NOT NULL,
          submitter           TEXT    NOT NULL,
          job_class           TEXT    NOT NULL,
          retry_safety        TEXT    NOT NULL
                              CHECK (retry_safety IN ('idempotent', 'side_effects', 'checkpointed')),
          max_runtime_seconds INTEGER NOT NULL CHECK (max_runtime_seconds > 0),
          spec_expires_at     INTEGER NOT NULL,
          memory_bytes        INTEGER NOT NULL CHECK (memory_bytes > 0),
          cpu_millis          INTEGER NOT NULL CHECK (cpu_millis >= 0),
          gpus                INTEGER NOT NULL CHECK (gpus BETWEEN 0 AND 1),
          macos_vm_slots      INTEGER NOT NULL CHECK (macos_vm_slots BETWEEN 0 AND 2),
          phase               TEXT    NOT NULL CHECK (phase IN ('admitted', 'start_requested', 'told_started',
                                'executing', 'finished', 'refusing', 'reported', 'dropped', 'fenced')),
          admitted_at         INTEGER NOT NULL,
          offer_expires_at    INTEGER NOT NULL,
          told_started_at     INTEGER,
          executing_at        INTEGER,
          ended_at            INTEGER,
          cancel_hash         BLOB    CHECK (cancel_hash IS NULL OR length(cancel_hash) = 32),
          PRIMARY KEY (job_id, attempt),
          CHECK (executing_at IS NULL OR told_started_at IS NOT NULL)
        ) STRICT;
        CREATE INDEX attempts_open ON attempts (phase) WHERE phase NOT IN ('reported', 'dropped', 'fenced');

        CREATE TRIGGER attempts_ended_are_final BEFORE UPDATE ON attempts
        WHEN OLD.phase IN ('reported', 'dropped', 'fenced')
        BEGIN SELECT RAISE(ABORT, 'an ended attempt never changes'); END;

        CREATE TABLE outbox (
          job_id      TEXT    NOT NULL,
          attempt     INTEGER NOT NULL CHECK (attempt > 0),
          outcome     TEXT    NOT NULL CHECK (outcome IN ('succeeded', 'failed', 'canceled', 'refused',
                        'infrastructure_failure')),
          exit_code   INTEGER,
          reason      TEXT,
          object      BLOB    NOT NULL,
          queued_at   INTEGER NOT NULL,
          answered_at INTEGER,
          answer      TEXT,
          PRIMARY KEY (job_id, attempt),
          CHECK ((answered_at IS NULL) = (answer IS NULL))
        ) STRICT;
        CREATE INDEX outbox_pending ON outbox (queued_at) WHERE answered_at IS NULL;

        CREATE TRIGGER outbox_answers_are_final BEFORE UPDATE ON outbox
        WHEN OLD.answered_at IS NOT NULL
        BEGIN SELECT RAISE(ABORT, 'an answered result never changes'); END;

        CREATE TABLE worker_events (
          sequence INTEGER PRIMARY KEY CHECK (sequence > 0),
          at       INTEGER NOT NULL,
          job_id   TEXT,
          attempt  INTEGER,
          event    TEXT    NOT NULL,
          reason   TEXT    NOT NULL
        ) STRICT;

        CREATE TRIGGER worker_events_no_update BEFORE UPDATE ON worker_events
        BEGIN SELECT RAISE(ABORT, 'worker_events is append-only'); END;

        CREATE TRIGGER worker_events_no_delete BEFORE DELETE ON worker_events
        BEGIN SELECT RAISE(ABORT, 'worker_events is append-only'); END;
        """),
    // The pinned node and the event log refuse a replace too: a replace deletes the row it conflicts with without
    // firing the delete trigger.
    Migration(
      component: "worker", version: 2,
      sql: """
        CREATE TRIGGER node_no_replace BEFORE INSERT ON node
        WHEN EXISTS (SELECT 1 FROM node)
        BEGIN SELECT RAISE(ABORT, 'the node id is pinned'); END;

        CREATE TRIGGER worker_events_no_replace BEFORE INSERT ON worker_events
        WHEN EXISTS (SELECT 1 FROM worker_events WHERE sequence = NEW.sequence)
        BEGIN SELECT RAISE(ABORT, 'worker_events is append-only'); END;
        """),
    // The attempts and the outbox refuse a replace too, on each key and the rowid, and an update that gives a row a
    // key another row holds: either deletes that other row without firing a trigger, past the guard on its updates.
    // The insert guards test `NEW.rowid` to refuse a replace on the rowid. When an insert gives no rowid, SQLite's
    // docs leave `NEW.rowid` in a BEFORE INSERT trigger undefined; in practice it is -1 (checked on 3.37.2, 3.45.1,
    // 3.54.0 and 3.55.0, and pinned by a test). A different value could only refuse legitimate inserts, failing
    // loud, and never let a replace through. A row stored at rowid -1 would block every later insert into its table.
    Migration(
      component: "worker", version: 3,
      sql: """
        CREATE TRIGGER attempts_no_replacing_update BEFORE UPDATE ON attempts
        WHEN EXISTS (SELECT 1 FROM attempts WHERE job_id = NEW.job_id AND attempt = NEW.attempt
            AND rowid IS NOT OLD.rowid)
          OR EXISTS (SELECT 1 FROM attempts WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid)
        BEGIN SELECT RAISE(ABORT, 'an attempt is never replaced'); END;

        CREATE TRIGGER attempts_no_replace BEFORE INSERT ON attempts
        WHEN EXISTS (SELECT 1 FROM attempts WHERE job_id = NEW.job_id AND attempt = NEW.attempt)
          OR EXISTS (SELECT 1 FROM attempts WHERE rowid = NEW.rowid)
        BEGIN SELECT RAISE(ABORT, 'an attempt is never replaced'); END;

        CREATE TRIGGER outbox_no_replacing_update BEFORE UPDATE ON outbox
        WHEN EXISTS (SELECT 1 FROM outbox WHERE job_id = NEW.job_id AND attempt = NEW.attempt
            AND rowid IS NOT OLD.rowid)
          OR EXISTS (SELECT 1 FROM outbox WHERE rowid = NEW.rowid AND rowid IS NOT OLD.rowid)
        BEGIN SELECT RAISE(ABORT, 'a result is never replaced'); END;

        CREATE TRIGGER outbox_no_replace BEFORE INSERT ON outbox
        WHEN EXISTS (SELECT 1 FROM outbox WHERE job_id = NEW.job_id AND attempt = NEW.attempt)
          OR EXISTS (SELECT 1 FROM outbox WHERE rowid = NEW.rowid)
        BEGIN SELECT RAISE(ABORT, 'a result is never replaced'); END;
        """),
  ]
}
