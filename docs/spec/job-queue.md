# Job queue

Status: implemented in `CerebryteQueue` and served by the coordinator ([`openapi.yaml`](../../Sources/CerebryteAPI/openapi.yaml)). M0 scope: one queue, bands, placement by fit, per-identity limits, retries and fencing. Promotion after wait targets, reserves, pre-emption and reservations are M1 ([scheduling.md](../scheduling.md)).

The coordinator's job state machine, written so another implementation can reproduce its decisions. The objects it acts on are specified in [job-spec.md](job-spec.md). Times are Unix seconds from the coordinator's clock.

## What the coordinator checks

The coordinator holds no authority ([architecture.md](../architecture.md)). It verifies every signed request as a courtesy, to drop junk and to know who is asking, and the worker or vault that acts verifies the same bytes again.

1. Every check of [signed-object.md](signed-object.md#verification) against the coordinator's current roster: its fleet id, the audience for the object type, the roster's minimum suite and the lifetimes in [job-spec.md](job-spec.md#object-types). With no roster loaded, every signed request is refused with `roster_unavailable` (HTTP 503).
2. The signer's identity kind (`wrong_identity_kind`).
3. The body ([job-spec.md](job-spec.md)).
4. The rules on this page: ownership, limits, the state machine.
5. Only then is the object recorded against replay, in the same database transaction as the change it makes. A request whose change fails, or is interrupted by a crash, leaves no replay record: the client may send the same object again.

Every object accepted under a development roster or the development key is also logged, in the same transaction, with its signer, unique id and type.

The coordinator does not evaluate grants yet. It will for the operations where it is the only verifier (claim, start, heartbeat, result and the status reads), which is scheduling-plane control only; job specs and cancels are evaluated by the workers and the vault that act on them. Grant evaluation is tracked in diamondgate/cerebryte#9, and each operation's `x-cerebryte-authz` says what is enforced today ([permissions.md](../permissions.md)).

Reads (`getJob`, `listJobs`) are not signed individually; they belong to an encrypted session, which identifies the peer. Until sessions exist, reads are refused with `session_required` (HTTP 401).

## Jobs

| State | Meaning | Terminal |
|---|---|---|
| `queued` | Waiting for a node. | |
| `assigned` | Offered to one node, not yet started. | |
| `running` | Started by its node. | |
| `cancel_requested` | The submitter cancelled it while running; its node is told to stop. | |
| `succeeded` | | yes |
| `failed` | Failed on its own, or ran out of retries. | yes |
| `cancelled` | | yes |
| `expired` | The spec expired before the job started. | yes |
| `outcome_unknown` | A `side_effects` job whose run was interrupted. Waits for the operator. | no |

Terminal states never change; the database refuses it as well. `outcome_unknown` is not terminal: a late result from the job's node resolves it (see [Fencing](#fencing)), and later the operator will.

## Attempts

Every offer of a job to a node is an attempt, numbered from 1 per job. A job has at most one live attempt (`offered` or `running`) at a time; the database enforces it.

| State | Meaning |
|---|---|
| `offered` | Offered to the node in answer to a claim. |
| `running` | The node acknowledged the offer and started the job. |
| `succeeded`, `failed`, `cancelled` | Ended as the node reported. An `infrastructure_failure` report ends the attempt as `failed`. |
| `abandoned` | Offered, never started: the offer timed out, the node went suspect, or the spec expired. |
| `refused` | The node refused the job before starting it. |
| `lost` | The node was lost while running it. |

Ended attempts never change, except that a `lost` attempt of an `outcome_unknown` job takes its node's late result once.

### Offer, then start

A node asks for work with a `job-claim`. The coordinator answers with an offer (the job id, the attempt number, the exact job-spec bytes and the offer's expiry) or HTTP 204 when nothing fits within the claim's wait. The node verifies the job spec itself, then either acknowledges with `attempt-start` and only then starts the job, or reports `refused`.

An offer not started within the offer timeout (60 s) is abandoned and the job requeued. A start that arrives after the offer expired is refused with `offer_expired`; one that arrives after the spec expired is refused with `job_expired` and the job expires. A start for an attempt that is no longer offered is `stale_attempt`.

A refusal ends the attempt as `refused`, requeues the job, and records the node: that node is never offered the job again.

A heartbeat that lists an offer the node holds also settles it. While the offer stands, listing it is the start (reason `started_by_heartbeat`). If the offer has lapsed, the job is requeued as for an offer timeout, without a stop instruction. If the spec has expired, the job expires and the attempt is fenced as superseded.

A node must have sent a heartbeat and be alive to claim (`heartbeat_required`).

### Limits on what a node holds

| Limit | Default | Effect |
|---|---|---|
| Waiting claims per node | 1 | A newer claim replaces the node's oldest waiting one, which ends with HTTP 204. |
| Unstarted offers per node | 4 | A node holding this many is offered nothing more until it starts or loses one. |
| Lapsed offers before exclusion | 3 | A node that let this many offers of one job lapse (timed out, or abandoned when it went suspect) is never offered that job again. |

## Transitions

Every change is one row in the job's history, with the time, the states, the attempt and node when there is one, and a reason. The history is append-only. Events that do not appear here do not apply in that state, and the request is refused.

| From | Event | To | Reason |
|---|---|---|---|
| (new) | accepted | `queued` | `submitted`, or `submitted_under_development_key` under a development roster |
| `queued` | offered to a node | `assigned` | `offered` |
| `queued` | submitter no longer active in the roster, found when placing | `cancelled` | `submitter_not_active` |
| `queued`, `assigned` | spec expired | `expired` | `spec_expired` |
| `queued`, `assigned` | cancel | `cancelled` | `cancelled_by_submitter` |
| `assigned` | started | `running` | `started` |
| `assigned` | listed by its node in a heartbeat while the offer stands | `running` | `started_by_heartbeat` |
| `assigned` | offer timed out | `queued` | `offer_timed_out` |
| `assigned` | node suspect | `queued` | `node_suspect` |
| `assigned` | refused | `queued` | `refused_by_worker` |
| `running` | cancel | `cancel_requested` | `cancel_requested` |
| `running`, `cancel_requested` | result `succeeded` | `succeeded` | `succeeded` |
| `running`, `cancel_requested` | result `failed` | `failed` | `job_failed` |
| `running` | result `cancelled` | `cancelled`; `outcome_unknown` if `side_effects` | `cancelled_by_worker` |
| `cancel_requested` | result `cancelled` | `cancelled`; `outcome_unknown` if `side_effects` | `cancelled_by_submitter` |
| `running` | result `infrastructure_failure`, or node lost | see below | `infrastructure_failure` or `node_lost` |
| `cancel_requested` | result `infrastructure_failure`, or node lost | `cancelled`; `outcome_unknown` if `side_effects` | `infrastructure_failure` or `node_lost` |
| `outcome_unknown` | late result `succeeded`, `failed` or `cancelled` from the node of its lost attempt | that outcome | `late_result` |

An infrastructure failure of a running job:

| Retry safety | Retries left, and the spec outlives the back-off | To | Reason |
|---|---|---|---|
| `side_effects` | any | `outcome_unknown` | the cause |
| `idempotent`, `checkpointed` | yes | `queued`, not offered before the back-off ends | the cause |
| `idempotent`, `checkpointed` | no retries left | `failed` | `retries_exhausted` |
| `idempotent`, `checkpointed` | the spec expires during the back-off | `failed` | `expired_before_retry` |

`checkpointed` jobs are retried like `idempotent` ones; resuming from the checkpoint is the worker's part. A job's own failure is never retried in M0.

## Placement

When a node claims, the coordinator places against the roster it holds at that moment, never the one a waiting claim arrived under. A queued job whose submitter is no longer active in that roster is cancelled (`submitter_not_active`), but only if the roster is at least as new as the one the job was accepted under; an older roster leaves the job alone.

The coordinator considers every `queued` job whose back-off has ended and whose spec has not expired. A job fits the node when:

- the node has not refused it, nor let its offers lapse too often ([limits](#limits-on-what-a-node-holds)),
- every label it asks for is one of the node's labels **in the roster** (never the node's own claim),
- its memory, GPUs and macOS VM slots fit in the node's capacity from its last heartbeat, less what the node's live attempts hold, and
- its submitter is below the live-attempt limit, if limited.

Of the jobs that fit, the node is offered the one with the most urgent band, then the earliest submission, then the lowest job id (byte order). The order uses integers only; nothing is random, so two implementations make the same choice.

Waiting claims are woken when work is queued or requeued, or capacity or a limit is freed (a cancel, a start, a result, an expiry). Nothing wakes them when a retry's back-off ends: the job is found by the next claim after it.

## Per-identity limits

Every submitter except an operator device is limited, by default, to 20 jobs `queued` at once (further submissions are refused with `quota_exceeded`, HTTP 429) and 2 live attempts (further jobs wait). An object whose job is already queued is answered with that job even at the limit.

## Fencing

Each heartbeat lists the attempts the node has started, at most 256; duplicates are ignored (more is `invalid_body`). For each, the coordinator answers with a stop instruction, or nothing if the node may carry on. It stops work on its own word only where a newer attempt exists, the job is terminal, or the attempt is another node's:

| Stop reason | When | Logged |
|---|---|---|
| `unknown_attempt` | No such job or attempt. | no |
| `not_assigned_to_node` | The attempt belongs to another node. | on the reporting node, once per attempt (`fenced_not_assigned_to_node`); never in the other job's history |
| `superseded` | A newer attempt of the job exists, or the job is terminal. | in the job's history, once per attempt (`fenced_superseded`), state unchanged |
| `cancelled` | The job is `cancel_requested`. Carries the submitter's signed cancel, which the worker verifies before stopping. | |

Anything else is left running. In particular, the latest attempt of an `outcome_unknown` job is never stopped, and a lost attempt of a requeued job is stopped only once a newer attempt exists. The node of a lost attempt of an `outcome_unknown` job may still report its result: `succeeded`, `failed` or `cancelled` moves the job to that outcome (`late_result`) and stores the signed result on the attempt; `infrastructure_failure` and `refused` are `outcome_not_allowed`.

Attempts a heartbeat does not list are left alone: their results may still be on the way.

## Node liveness

| State | After | Effect |
|---|---|---|
| alive | a heartbeat | May claim. |
| suspect | 60 s without a heartbeat | Its offers are abandoned and the jobs requeued. Running attempts continue. |
| lost | 180 s without a heartbeat | Its running attempts are `lost`: an infrastructure failure. |

Silence is measured from the later of the last heartbeat and the coordinator's own start, so a coordinator restart does not make every node lost. A heartbeat issued before the last one accepted is `stale_heartbeat`.

The coordinator applies time-based changes (spec expiry, liveness, offer timeouts) every sweep interval, and checks expiry again when a node starts an attempt.

## Repeats and idempotency

A signed object is accepted once. Sending the same object again, or a copy with different signature bytes (signatures are malleable), is a repeat:

| Object | A repeat |
|---|---|
| `job-spec` | Returns the existing job (HTTP 200 instead of 201). The same signer and unique id with different content is `conflicting_resubmission`. |
| `job-cancel` | Returns the job, if it is cancelled or `cancel_requested`. Cancelling an already cancelled job with a new object also returns it. |
| `job-claim` | Returns the same offer while it stands. |
| `attempt-start` | Returns the job while the attempt is running. |
| `attempt-result` | Returns the job, if it is the result already recorded. |
| `heartbeat` | Refused as `replayed`. |

Anything else is refused as `replayed` (HTTP 409). A repeat is answered only while its signer is still active in the roster.

## Ownership

A submitter sees and cancels only its own jobs: another submitter's job is reported as `not_found` (HTTP 404), so job ids do not leak. A node may start and report only its own attempts (`not_own`, HTTP 403).

## Tunable values

Every value below is tunable, each within a hard safety range the engine enforces. Operators will tune them within bounds set at the vault console, by a presence-signed tuning object from a workstation with Touch ID (diamondgate/cerebryte#9). Until that lands, the coordinator runs with the defaults.

| Setting | Default | Safety range |
|---|---|---|
| Retry back-off | 30 s before the first retry, 120 s before the second | at most 10 steps, each 1 s to 24 h |
| Offer timeout | 60 s | 10 s to 1 h |
| Longest claim wait | 25 s | 1 s to 120 s |
| Sweep interval | 5 s | 1 s to 60 s |
| Node suspect | 60 s without a heartbeat | 15 s to 1 h |
| Node lost | 180 s without a heartbeat | 30 s to 24 h, and longer than suspect |
| Queued jobs per submitter | 20 | 1 to 10 000 |
| Live attempts per submitter | 2 | 1 to 1 000 |
| Waiting claims per node | 1 | 1 to 16 |
| Unstarted offers per node | 4 | 1 to 64 |
| Lapsed offers before exclusion | 3 | 1 to 100 |

Fixed values:

| Setting | Value |
|---|---|
| Attempts listed per heartbeat | at most 256 |
| HTTP idle timeout | 60 s; a claim held open is not idle |
| `Retry-After` on HTTP 503 | 5 s |
| Store busy timeout | 5 s |

## Storage

The queue lives in `coordinator.sqlite` in the coordinator's state directory, with the replay records of every accepted object, so a restarted coordinator still refuses replays. Restoring a snapshot keeps them: the restore carries every replay record of the database it replaces, and holds each of its jobs' (submitter, unique id) until the spec's expiry plus 120 s, so no object accepted since the snapshot can be accepted again. Two more append-only logs sit beside the job histories: fences of other nodes' attempts, per node, and acceptances under the development key. Jobs are kept; nothing prunes them yet. The schema is applied by numbered migrations, recorded with checksums; before applying any to an existing database, the coordinator takes a snapshot. Operating the state directory is described in [operations.md](../operations.md#coordinator-state).
