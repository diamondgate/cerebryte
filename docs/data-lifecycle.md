# Data lifecycle

Status: designed, not yet implemented.

## Job outputs

- Jobs declare their output paths. Only those are kept; everything else is wiped with the job's container or VM.
- Default retention is 14 days per job class. Pinned outputs are kept until unpinned.
- Per-job size caps and per-node disk quotas apply, tied to a disk-space alert.
- Outputs of jobs that used secrets or production data are marked sensitive automatically: encrypted at rest, not served to client devices, shorter default retention (7 days).

## Storage

Outputs stay on the node that ran the job by default. The storage interface allows a storage node or S3-compatible object storage to be added later as a setting. Every output is encrypted with its own key, so off-site storage only ever holds ciphertext.

## CI runner artifacts

Jobs from GitHub Actions on fleet runners keep using GitHub's artifacts and cache. Workflows that use secrets should not upload sensitive outputs, because `upload-artifact` sends them to GitHub even from a self-hosted runner.

## Caches

One cache per trust level. A job writes only its own level's cache and reads caches at its own level or higher. Model weights live in a shared read-only store, verified against pinned hashes. Release builds use no cache.

## Production-data exports

- Each export is encrypted with its own vault-held key. Deleting an export destroys the key.
- A configurable number of daily exports is kept (default 7).
- Reading an export requires a lease, like a secret.
- Only entitled job classes holding a lease may read an export.

### Agent access

- Agents may analyze an export only inside a sealed analysis job class: no network access, declared outputs marked sensitive automatically, and any fix returned as a proposal for human review, never a direct write.
- Local models on the fleet may query export rows inside that class.
- Cloud-hosted models receive only aggregates and findings (counts, distributions, record IDs, the failing check), unless the operator enables raw rows for a job class.
- Each export source carries a "contains personal data" flag (default "yes"). Raw rows can be enabled for cloud-hosted agents only when the flag is "no". Local models in the sealed class are unaffected. See [vault.md](vault.md).

## Log retention

| Data | Default | Configurable |
|---|---|---|
| Job logs | 30 days | yes |
| Metrics | 13 months | yes |
| Vault journal | indefinite | yes |
| Coordinator log of requests accepted under the development key | 14 days, then pruned ([job queue](spec/job-queue.md#storage)) | no |
| Coordinator log of queue tunings and scheduling policy changes | indefinite ([job queue](spec/job-queue.md#storage)) | no |
| Roster chain on the coordinator (every roster from version 1) | the life of the state database ([roster.md](spec/roster.md#persistence-and-catch-up)) | no |
| Roster checkpoints | only the newest | no |
| Relay admission record on the coordinator | only the newest, of the current roster: replaced by a newer one, dropped when a newer roster is adopted, and kept once expired until then ([relay.md](spec/relay.md#the-coordinator)) | no |
| Enrollment messages on the coordinator (the authority's prekey, token slots, requests and responses, none of which it can open) | until each expires: a slot 600 s at most, a request until its slot's expiry plus 120 s, a response an hour at most ([enrollment.md](spec/enrollment.md#routing)) | no |
| Worker attempts (the worker's job history, each with its signed job spec) | kept; nothing prunes them yet, as for the coordinator's jobs ([worker.md](spec/worker.md)). One row per attempt offered to the worker: its job spec's size (about 4 KB for a small spec, more for a larger payload) plus about 200 bytes | no |
| Worker event log | kept; nothing prunes it yet. About 5 rows per attempt run (admitted, told started, executing, finished, reported), each about 100 bytes; fewer for an attempt refused or dropped | no |
| Job specs a client submitted (its `client.sqlite`), kept to judge results by | 90 days after each is recorded by default (configurable from 1 to 3 650 days), and only once its job can no longer run, by the last second it could, kept with the record; then pruned by `submit`, at most 256 at each ([cli.md](cli.md#job-specs-kept)). A record with no such second, as one whose spec does not parse, is kept. `client.sqlite` does not shrink: the space of pruned records is reused. The snapshot the client keeps in `snapshots/` from before client migration 3, as from before any migration, keeps every spec it held until that snapshot is removed | yes |
| Model gateway usage journal (its `gateway.sqlite`: each model request's route, signed object, reservation and charge, with no prompt, reply or salt) | 13 months by default, the current one counted (configurable from 2 to 120, `model_usage_retention_months`), by the UTC month the request counts in; then pruned at the gateway's sweep, at most 256 rows at each, never a request still running ([gateway.md](spec/gateway.md#the-usage-journal)). The snapshot the gateway keeps in `snapshots/` from before a migration keeps the journal it held until that snapshot is removed | yes |
| Worker results the coordinator has answered (the worker's outbox) | 24 hours after the answer by default (configurable from 1 hour to 30 days), then pruned by the worker; a result still waiting is kept until answered ([worker.md](spec/worker.md)) | no |

The roster chain, the tuning and policy logs and the worker event log are append-only: the database refuses to change, delete or replace an entry. So is the development-key log, except that the sweep deletes an entry once it is 14 days old. The jobs, their attempts and recipients, the enrollment requests, and the worker's attempts and outbox allow only some changes; the database refuses to replace a row of any of them, by an insert or by an update that takes another row's key.

Logs stay on the worker that ran the job. Leased values and their encoded forms are scrubbed before logs leave a node. Logs of secret-bearing jobs are not served to client roles. Disk-space monitoring on log stores and partitions is a core metric and alert.

## Log and audit forwarding (planned)

Planned after M2: forwarding to a SIEM over OTLP or syslog-over-TLS. Audit events are forwarded by default; job logs are opt-in per job class.

## Open questions

- Artifact handling in the queue/worker protocol is undecided.
- Log retention and dashboards are only partly decided; the defaults above are the decided part.
