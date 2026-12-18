# Worker

Status: implemented. The checks on this page are in `CerebryteJobs` (`WorkerVerifier`), tested on macOS and Linux. The worker agent that runs them, `cerebryte-worker` (`CerebryteWorker`), is macOS only and runs one task, the built-in `cerebryte.diagnostic` ([job-spec.md](job-spec.md#payload)); containers, macOS VMs and leases are later work. How to run one is in [Getting started](../getting-started.md#run-a-worker); its state directory, logs, alerts and settings are in [Operations](../operations.md#worker-state).

The coordinator holds no authority ([architecture.md](../architecture.md)). It passes job specs and cancels on to the worker as the exact signed bytes it received. The worker that acts on them verifies those bytes itself, against its own verified roster, before it runs anything or stops anything. Nothing the coordinator says is taken on trust: a hostile or mistaken coordinator can offer the worker anything, and the checks below decide.

A worker checks against:

- its current verified roster ([roster.md](roster.md)) and the highest roster epoch it has accepted, raised only from rosters;
- its own roster id, which names its labels and its `node.jobs.run` grant;
- its clock, in whole seconds;
- its replay store ([signed-object.md](signed-object.md#identity-replay-and-hashing));
- for a job spec, its own record of the job: the highest attempt of it this worker recorded, and whether an earlier attempt of it began executing here, or has not ended and still may.

## Verifying a job spec

An offer is a job id, an attempt number and the job-spec bytes ([job-queue.md](job-queue.md#offer-then-start)). The worker checks it in this order. The first check that fails names the refusal.

```mermaid
flowchart TD
  offer([offer: job id, attempt, spec bytes]) --> o{offer names<br/>this spec?}
  o -- yes --> s{signed object<br/>valid?}
  o -- no --> om[offer_mismatch]
  s -- yes --> k{signer may<br/>submit jobs?}
  s -- no --> sr[signed-object reason]
  k -- yes --> b{body valid, payload<br/>opens, attempt valid?}
  k -- no --> wk[wrong_identity_kind]
  b -- yes --> n{this node's own<br/>grant and labels?}
  b -- no --> br[body reason, a sealing reason,<br/>invalid_payload or stale_offer]
  n -- yes --> j{submitter's<br/>jobs.submit?}
  n -- no --> nr[evaluator's reason<br/>or labels_not_matched]
  j -- yes --> t{built-in task<br/>with no tiers?}
  j -- no --> jr[evaluator's reason]
  t -- yes --> admitted([on to local admission])
  t -- no --> tr[unsupported_task<br/>or leases_unavailable]
```

| # | Check | Refusal reason |
|---|---|---|
| 0 | The offer's `job_id` is the lowercase hex of the spec's content hash, and the attempt number is at least 1. | `offer_mismatch`, with a detail; `malformed` if the bytes are not a signed object |
| 1 | Every check of [signed-object.md](signed-object.md#verification) against the worker's roster: object type `job-spec`, audience `workers`, the lifetime in [job-spec.md](job-spec.md#object-types), the roster's fleet id and minimum suite, an epoch no older than the highest seen, the clock tolerance, and a signer that is active and not expired. A spec already recorded is a [repeat](#later-attempts). | the signed-object reason |
| 2 | The signer is an operator device, a client device or an agent. | `wrong_identity_kind` |
| 3 | The body, under the same rules as the coordinator, by the same code ([job-spec.md](job-spec.md#job-spec)). Then the [payload](job-spec.md#payload) is opened ([Opening the payload](#opening-the-payload)), and its plaintext checked against the payload's rules. Then the worker's own record of the job: the attempt must be above every attempt of it this worker recorded, and a job with `side_effects` retry safety that already began executing here is never taken again, nor while an earlier attempt of it has not ended and still may. | `malformed_body` and the other body reasons, `invalid_body`, `band_not_allowed`; a sealing reason; `invalid_payload` with a detail; `stale_offer` |
| 4 | **This node's own entitlement:** its `node.jobs.run` grant, evaluated for the job's class and the node's roster labels, and every label the job requests is one of the node's roster labels. | the evaluator's reason, with the detail `node.jobs.run`; `labels_not_matched` |
| 5 | **The submitter's grant:** `jobs.submit`, evaluated for the signer with the job's class, the labels it requests, the tiers and repos its payload names, and the evidence of its signatures ([grants.md](grants.md)). This holds even though the coordinator queued the job. | the evaluator's reason, for example `out_of_scope`, `presence_required` or `template_required`, with the detail `jobs.submit` |
| 6 | The task is one this engine runs, as its own class: the engine reserves the job-class prefix `cerebryte.`, each built-in task runs only as its own class there, and that class runs nothing else. Then a job that names any tier is refused, since no lease can be issued yet. | `unsupported_task`, with a detail; `leases_unavailable` |
| 7 | **Local admission:** the job's memory, GPU and macOS VM slots fit in what the node has left, its [allocatable capacity](#capacity) less what the attempts it holds already take. | `insufficient_capacity` |
| 8 | The roster is current enough for the work: a checkpoint for it within the bound for work without secrets, or the secret-bearing bound for a job that names tiers ([permissions.md](../permissions.md#roster-staleness)). | `roster_stale_for_work` |

Why this order:

- Structure comes before authority, so junk costs no grant evaluation.
- The node's own entitlement comes before the submitter's: a node never runs work outside its own grant, whatever it is offered.
- `leases_unavailable` comes after `jobs.submit`, so tier ceremonies are enforced and visible even while no job naming a tier can run.

Checks 0 to 6 record nothing. The worker checks and records through a verifier for the roster it holds, and builds a new one whenever the roster changes. A spec checked through one verifier is recorded only through that same verifier, and only if neither the spec nor its signer has expired since; a later attempt is confirmed the same way. Otherwise it is checked again under the current roster. Checks 7 and 8 depend on what the worker holds at that moment, so they run inside the transaction that records the attempt. Only when it admits the attempt does it record the spec against replay. That replay record and the attempt are written in one transaction. A crash between the two would otherwise leave the spec recorded with no attempt behind it: a later offer of the same attempt would then be refused as `replayed`, which excludes the node from the job for good.

Every job spec and cancel the worker acts on under a development roster is marked as accepted under the development key ([signed-object.md](signed-object.md#verification)), and the worker logs the mark each time: for later attempts and for a cancel delivered again too.

### Opening the payload

Inside check 3, after the body's schedule and before the payload's own rules, the worker opens the payload's [sealed box](sealed-box.md#opening) with the prekeys it holds ([Prekeys](#prekeys)), under the binding of the job spec that carries it. The first failure names the refusal:

| Step | Refusal reason |
|---|---|
| The payload is a sealed box: it begins with the box version 1 | `payload_not_sealed` |
| The box parses exactly: version, counts, order, lengths, no trailing bytes | `invalid_sealed_payload` |
| Its suite is implemented, and at least the roster's minimum | `unknown_suite`, `suite_below_floor` |
| This node is one of its recipients | `payload_not_for_this_node` |
| This node still holds the prekey the box names for it | `prekey_not_held` |
| The wrapped key and the content open under the job spec's binding | `payload_unseal_failed` |
| The padding is zeros, then the payload's rules | `invalid_payload` |

Each is a refusal: the node is excluded from the job, and another recipient may take it. None refuses nothing, since nothing the worker could fetch would change the answer. A cleartext payload is refused in every fleet, development fleets included. `payload_unseal_failed` also raises an alert every time: an honest submitter never causes it, so it means corruption or tampering, such as a box lifted from another submitter's job.

The plaintext is never stored. The attempt keeps the sealed spec, and the worker opens it again when it runs the attempt, after a restart too. If it can no longer open it then, the attempt ends as `infrastructure_failure` with the sealing reason, never run.

### Later attempts

A job can be offered to the same worker again, as a later attempt after a retry. Its spec is then already recorded against replay:

- The worker takes it only for a job it has a record of, found by the offer's job id. Since the job id is the spec's content hash, a record means this worker recorded these exact bytes. Any other object recorded under the same signer and unique id is refused as `replayed`.
- It is checked again in full, its signatures and its signer's standing included, except that the replay store must already hold it.
- The attempt must be above every attempt of the job this worker recorded (`stale_offer`), and a `side_effects` job that already began executing here is never taken again, nor while an earlier attempt of it has not ended and still may (`stale_offer`).
- A copy with mirrored or recombined signatures has the same content hash, so it is the same job: a repeat, never a new one.

### What refuses nothing

Three outcomes are not refusals. The worker does not report them, since a refusal would exclude it from the job for good. Each names how the worker recovers instead:

| Outcome | Recovery | What the worker does |
|---|---|---|
| `roster_stale` | fetch roster | The spec names a newer roster than the worker holds. The worker fetches that roster, builds a verifier for it and checks again. |
| `replay_store_unavailable` | retry store | The worker retries its store. |
| `checked_by_another_verifier` | check again | The spec was checked through another verifier than the one it is being recorded through: one for a roster replaced since, a rebuilt one, or another node's. The worker admits the offer again through the verifier for the roster it now holds, and records that admission. It never records the earlier admission. |

If the offer lapses meanwhile, it lapses ([job-queue.md](job-queue.md#offers-that-lapse)).

### Refusing

A refusal is an `attempt-result` with outcome `refused` and the refusal reason as its `reason` ([job-spec.md](job-spec.md#attempt-result)). The coordinator ends the attempt, requeues the job, counts no retry, and never offers the job to this node again ([job-queue.md](job-queue.md#offer-then-start)).

Reasons: `offer_mismatch`, `stale_offer`, every signed-object reason, `wrong_identity_kind`, every body reason, `invalid_body`, `band_not_allowed`, the sealing reasons ([Opening the payload](#opening-the-payload)), `invalid_payload`, every grant denial reason, `labels_not_matched`, `unsupported_task`, `leases_unavailable`, `insufficient_capacity`, `roster_stale_for_work`.

A refusal is queued in the worker's outbox in the transaction that records it, so a lost connection does not lose it ([Outages](#outages)).

## Prekeys

A worker publishes a [prekey](sealed-box.md#prekeys) so submitters can seal jobs to it. Once it holds a roster that keeps it in service, it makes a new one when it holds none that is valid, every 24 hours, as soon as it adopts a roster that raises the epoch, and when a heartbeat reply names a prekey it does not hold (for example after its state directory was restored). It signs each with its identity key for 172 800 s, under the epoch and roster version it holds, and logs `prekey_created`. Its current prekey is the newest it holds that was issued no more than 120 s ahead of its clock; one issued further ahead, by a clock that ran ahead, is passed over, and a new one is made.

An unknown prekey id is answered with a new prekey at most once every 15 minutes, only while the worker holds fewer than eight prekeys, and once per id: the worker remembers the last 64 ids it answered, so an id named again after 64 others is answered again. Each such id is logged as `unknown_prekey_named`. A coordinator naming unknown ids faster, by fault or on purpose, gets the current prekey published again instead, and `prekey_churn` is raised, at most once every 15 minutes.

Each heartbeat reply names the prekey the coordinator holds for the node (`prekey_id`, [job-queue.md](job-queue.md#prekeys)). When that is not the worker's current prekey, the worker publishes it with `PUT /prekeys`, in the background and under its back-off, and logs `prekey_published` once the coordinator names it. It records an event in its database only when that prekey differs from the last one it recorded since it started, so a coordinator that keeps forgetting the prekey cannot grow the event log without bound. A definitive refusal is logged as `prekey_publish_refused` and not sent again under the same roster; `roster_changed` is sent again. A refusal for its time window (`not_yet_valid`, `expired`) is logged the same way and sent again once the coordinator takes a request's time, such as the next heartbeat. It raises `clock_skew_suspected` once, unless a heartbeat or result already has, until a publication is accepted: accepted heartbeats do not end that episode, since it is the prekey's time that is refused.

Private prekeys never go in the database. Each is an owner-only file (mode 0600) in `prekeys/` in the state directory (mode 0700), named by the prekey's id: a type tag, the key's 64-byte integrity-checked representation, then its signed prekey. A file that is damaged, belongs to another node, or is open to others stops the worker from starting, naming the file; one left half written by a crash is removed at start ([Operations](../operations.md#worker-state)).

A prekey is deleted, with its file, once more than 86 640 s have passed since it expired: the longest a job spec may live after it was sealed, plus the clock tolerances. A prekey that an attempt not yet ended was sealed to is kept until that attempt ends, so the attempt can still be opened. Each deletion is logged as `prekey_deleted`, with an event.

When the coordinator has held no valid prekey of this node, one the worker holds and inside its validity, for 15 minutes of the worker's uptime, the worker raises `prekey_unpublished`, once until it is published again, unless the roster takes the node out of service or the coordinator refuses its heartbeats for its standing ([Claiming](#claiming)).

## Verifying a cancel

A cancel reaches a worker only inside a heartbeat reply. The reply carries `stop` with reason `cancelled` and the signed cancel, for an attempt the worker listed ([job-queue.md](job-queue.md#fencing)). The worker checks the cancel against the attempt's job, as it recorded the job when it admitted it.

| # | Check | Reason it is not obeyed |
|---|---|---|
| 0 | A cancel whose content hash equals the one stored with this attempt is obeyed again without another check (below). | |
| 1 | Every check of [signed-object.md](signed-object.md#verification): object type `job-cancel`, audience `workers`, a lifetime of at most 300 s, fleet, epoch, clock tolerance, and a signer that is active and not expired. | the signed-object reason |
| 2 | The signer is an operator device, a client device or an agent. | `wrong_identity_kind` |
| 3 | The body is strict ([job-spec.md](job-spec.md#job-cancel)), and its `job_id` is the attempt's job. | the body reason; `job_mismatch` |
| 4 | **Own only:** the cancel's signer is the identity that signed the job spec. | `not_own` |
| 5 | `jobs.cancel`, evaluated for the signer with the job's class and `own`, and the evidence of the cancel's signatures. | the evaluator's reason |

A cancel that fails is not obeyed: the attempt keeps running. A cancel from another identity is never obeyed, whatever that identity's grants say.

The same cancel arrives with every heartbeat reply until the attempt's result lands. When the worker first obeys a cancel, it records it against replay and keeps its content hash with the attempt, in one transaction. Recorded without the hash, the cancel would be refused as `replayed` on every later delivery, and never obeyed. A later delivery for that attempt whose content hash equals the stored one is that cancel. It is obeyed again with no check beyond parsing it and comparing the hash, even after it expires. The content hash commits to the header and body, so a copy with mirrored signatures is the same cancel too.

The match is by content hash alone. What ties a cancel to its attempt is how the worker stores the hash: once per attempt, compared only with deliveries for that same attempt, and never with a hash stored for another attempt. Any other cancel already recorded is refused as `replayed`, for example a recorded cancel relayed for another attempt.

The worker never relaxes a cancel's expiry: an expired cancel is not obeyed. `roster_stale`, `replay_store_unavailable` and `checked_by_another_verifier` refuse nothing here either. The worker recovers as for a job spec (fetch roster, retry store, check again through the verifier for the roster it holds), and the cancel arrives again with the next reply.

## Claiming

The worker heartbeats every 15 s, and claims work while it may: it holds a roster with a current enough checkpoint (check 8's bound for work without secrets), the roster lists it as active under the key it was set up with, and it has memory left for one more job. It waits for work as long as the coordinator's `maximum_claim_wait_seconds` from its last heartbeat reply allows, clamped into its own claim-wait limits ([Operations](../operations.md#worker-settings)), by default 1 s to 25 s. After an offer it admits, it claims again at once; after one it refuses, or an empty answer that came back well before the wait it asked for, it backs off first, so a coordinator cannot drive it in a loop of signed claims.

A worker with no roster signs its first heartbeat under epoch 0. The coordinator refuses it as `stale_epoch` and sends the roster chain and its checkpoint with the refusal; the worker verifies them against `fleet-trust.json`, adopts the newest, and signs again. From then on it signs under the roster it holds and takes newer rosters, and checkpoints, from heartbeat replies ([roster.md](roster.md#persistence-and-catch-up)). The coordinator sends rosters only to a node its current roster lists as active ([job-queue.md](job-queue.md#rosters)): a suspended, revoked or expired node gets the refusal's reason alone. That is `signer_not_active` or `signer_expired`, or `stale_epoch` when the roster that took it out of service also raised the epoch, since the epoch is checked first. The worker cannot verify the coordinator's word, so it takes such a refusal as a hint and acts on nothing it cannot undo. It logs `standing_refused` once, stops claiming, and raises neither `coordinator_unreachable`, since the coordinator answers, nor `prekey_unpublished`, until a heartbeat is accepted. Then it logs `standing_restored` and claims again. Meanwhile it keeps heartbeating, attempts already running go on, and results wait in the outbox to be sent again ([Outages](#outages)). A `stale_epoch` refusal that carries rosters, or one to a worker with no roster yet, is the usual catch-up instead. The worker catches up once a roster reinstates the node.

## Running an attempt

An attempt runs only once the coordinator has told the worker `started`, in answer to its start or to a heartbeat that lists it. Each step is written to the worker's database before the next begins.

```mermaid
flowchart TD
  offer([offer]) --> checks{checks 0 to 8}
  checks -- pass --> admitted[admitted]
  checks -- fail --> refusing[refusing:<br/>refusal queued]
  admitted --> requested[start_requested:<br/>start sent]
  requested -- 200, or a reply<br/>says started --> told[told_started]
  requested -- refused, withdrawn<br/>or lapsed --> dropped([dropped:<br/>nothing reported])
  requested -- stopped before<br/>it ever started --> refusing
  told --> executing[executing]
  executing -- exit, max runtime,<br/>cancel --> finished[finished:<br/>result queued]
  executing -- fencing stop --> fenced([fenced:<br/>nothing reported])
  finished --> reported([reported])
  refusing --> reported
```

| Start answer | What the worker does |
|---|---|
| 200 | `told_started`, then runs it |
| 503, 5xx, a transport error or a timeout | Sends the same start again after a back-off while it is valid, then a newly signed one. A heartbeat listing the attempt settles it meanwhile: `started` runs it, `withdrawn` drops it. |
| 409 `roster_changed` | Sends the same bytes again; the answer under the new roster is final |
| any other refusal | `dropped`: it never ran, and nothing is reported |

How a run ends:

| Event | Outcome |
|---|---|
| exit code 0 | `succeeded` |
| any other exit code | `failed`, with the exit code |
| `max_runtime_seconds` reached, measured on the worker's monotonic clock | `failed`, reason `max_runtime_exceeded`; not retried. The limit and the task race, so a task that takes exactly `max_runtime_seconds` may fail on the limit: give the limit headroom over the task's expected run |
| a cancel that verifies ([above](#verifying-a-cancel)) | `cancelled` |
| a roster that suspends or revokes the job's submitter | `cancelled`, reason `submitter_not_active` |
| a roster that takes the node itself out of service | `infrastructure_failure`, reason `node_not_active`; the worker claims nothing more |
| a heartbeat refused for the node's own standing, with no roster that says so ([Claiming](#claiming)) | none: the run goes on and its result is queued as ever; the worker claims nothing until a heartbeat is accepted |
| the executor failing for a reason that is not the job's | `infrastructure_failure` |

The result is signed and queued in the outbox in the same transaction that marks the attempt `finished`.

### Heartbeat replies

Every heartbeat lists the attempts the worker holds and has not reported. The reply answers each one:

| Reply | What the worker does |
|---|---|
| `started` | An attempt still waiting for its start answer is told started and runs; one running already carries on. |
| `withdrawn` | It never ran: `dropped`, and nothing is sent. |
| `stop`, reason `cancelled` | An attempt never told started is answered `refused`, whether or not its cancel verifies. For one that runs, the cancel is checked as [above](#verifying-a-cancel): one that verifies stops the run, which reports `cancelled`; one that does not is logged as `cancel_refused`, and the attempt runs on. |
| `stop`, reason `job_expired` | Obeyed only once the worker's own clock is past the spec's expiry plus 120 s. An attempt that never ran reports `refused`. |
| `stop`, reason `superseded`, `not_assigned_to_node` or `unknown_attempt` | Fencing: the run stops and the attempt is `fenced`. No result is sent, since the coordinator has given the work to another attempt or never had it. |
| an attempt the worker did not list | Ignored, and logged as `unexpected_attempt_reply`. |

## Capacity

The worker reports allocatable capacity: what it gives to jobs, not live free memory. It detects it once, at start:

| Field | Detected as |
|---|---|
| `memory_bytes` | physical memory less the system reserve ([scheduling.md](../scheduling.md#reserves)), or less `--system-reserve-bytes` when given |
| `cpu_millis` | active processor count × 1000 |
| `gpus` | 1 if the Mac has a Metal device, otherwise 0 |
| `macos_vm_slots` | 0 until a VM executor exists |

The worker refuses to start if the reserve is not below physical memory. The coordinator caps what a node reports with the node's `capacity_caps` in the roster.

## Restarts

At start, the worker settles what its last process left, by the phase each attempt reached:

| Phase | Meaning | What the worker does |
|---|---|---|
| `admitted` | verified; start never sent | `dropped`, reason `worker_restarted`; it lapses at the coordinator |
| `start_requested` | start sent, answer unknown | listed in the next heartbeat, whose reply settles it as above |
| `told_started` | told started; never began running | runs, but only once a heartbeat reply says it is still this node's with no stop for it, since it may have been stopped or given to another node meanwhile |
| `executing` | may have run in part | reports `infrastructure_failure`, reason `worker_restarted`, and never runs it again. The coordinator retries an idempotent job as a new attempt, and marks a `side_effects` job `outcome_unknown`. |
| `told_started` or `executing`, with a cancel obeyed before the restart | stopped already | reports `cancelled` |
| `finished` | result not yet answered | delivered from the outbox |

The built-in task runs inside the worker's own process, so nothing it started outlives the worker. A worker whose database cannot be settled refuses to start, naming the error; so does one whose stored roster chain no longer verifies ([Operations](../operations.md#worker-state)).

## Outages

The worker treats no outage as permanent:

- **Retries.** Every request to the coordinator is retried with a back-off from 1 s up to 30 s, with full jitter, for as long as it takes. A `Retry-After` on a 503 is honoured, up to the worker's `retry_after_ceiling_seconds`. A transport error, a timeout, a 5xx and a 409 `roster_changed` are retried; other refusals are answers.
- **Signing.** A heartbeat is signed afresh for every send, since a repeat would be refused as `replayed`. A claim, start or result is sent again as the same bytes while it is valid, so a repeat whose first answer was lost gets the same answer, and is signed again once it expires. After a `roster_changed` refusal, the worker applies any rosters the refusal carries and sends the same bytes again.
- **Results.** A result stays in the outbox until the coordinator answers it, then 24 hours more (`answered_result_retention_seconds`). A refusal of the node's own standing (`permission_not_granted`, `signer_not_active`, `signer_expired`, `stale_epoch`) keeps it, to be sent again once the standing or the roster is restored. A refusal for its time window (`expired`, `not_yet_valid`) keeps it too, to be signed again after a back-off that starts at a minute, since clocks out of step are not put right in seconds. A 409 `stale_attempt` or `outcome_not_allowed` means the coordinator has moved on, having either recorded an earlier copy whose answer was lost or ended the attempt: the worker stops sending it and raises `result_delivery_unconfirmed`.
- **Coordinator down.** Running attempts finish and their results wait in the outbox. Nothing new is claimed or started. Once no heartbeat has been accepted, or refused for the node's standing ([Claiming](#claiming)), for `coordinator_unreachable_after_seconds` (60 s by default), the worker raises `coordinator_unreachable`, once per outage; the next accepted heartbeat logs `coordinator_reachable`. On reconnecting, the heartbeat lists everything not yet reported, and the replies settle each attempt.
