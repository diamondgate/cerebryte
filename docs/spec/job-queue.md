# Job queue

Status: implemented in `CerebryteQueue` and served by the coordinator ([`openapi.yaml`](../../Sources/CerebryteAPI/openapi.yaml)). M0 scope: one queue, bands, placement by fit, per-identity limits, retries and fencing. Promotion after wait targets, reserves, pre-emption and reservations are M1 ([scheduling.md](../scheduling.md)).

The coordinator's job state machine, written so another implementation can reproduce its decisions. The coordinator also routes enrollment messages, which it stores and forwards and never acts on ([enrollment.md](enrollment.md#routing)). The objects it acts on are specified in [job-spec.md](job-spec.md). Times are Unix seconds from the coordinator's clock.

## What the coordinator checks

The coordinator holds no authority ([architecture.md](../architecture.md)). It verifies every signed request as a courtesy, to drop junk and to know who is asking, and the worker or vault that acts verifies the same bytes again.

1. Every check of [signed-object.md](signed-object.md#verification) against the coordinator's current roster: its fleet id, the audience for the object type, the roster's minimum suite and the lifetimes in [job-spec.md](job-spec.md#object-types). With no roster loaded, which is until the first roster is [published](#rosters), every signed request is refused with `roster_unavailable` (HTTP 503).
2. The signer's identity kind (`wrong_identity_kind`).
3. The body ([job-spec.md](job-spec.md)).
4. The roster. Steps 1 to 3 run as the request arrives, against the roster held then; the queue then takes requests one at a time and runs the rest against the roster held when it takes this one. If a roster was adopted in between, the request is refused as `roster_changed` (HTTP 409) before anything else, a repeat included, and nothing is recorded. The problem's `detail` names the roster version the request was checked under and the version held. Send the same bytes again: they are checked under the roster held now, which may refuse them for what it changed (`signer_not_active`, `stale_epoch`, a grant denial). A heartbeat refused this way carries the newer rosters ([Rosters](#rosters)): apply them before sending it again. A claim is checked only before it is recorded, so one already waiting is never refused for a roster change; each [placement](#placement) pass judges the node under the roster held then. A tuning is checked after the policy in force is recomputed ([Applying a tuning](#applying-a-tuning)).
5. The signer's grants and ownership, in an order fixed per operation (below). A grant denial is HTTP 403 with the evaluator's reason ([grants.md](grants.md)).
6. The other rules on this page: limits, the state machine, and for a start the node's capacity.
7. Only then is the object recorded against replay, in the same database transaction as the change it makes. A request whose change fails, or is interrupted by a crash, leaves no replay record: the client may send the same object again.

Every object accepted under a development roster or the development key is also logged, in the same transaction, with its signer, unique id and type.

The coordinator evaluates grants for scheduling-plane control only. It gains no authority over what runs: the workers and the vault decide that on the job spec and cancel they verify ([worker.md](worker.md)). Each operation's `x-cerebryte-authz` says what is enforced today ([permissions.md](../permissions.md#x-cerebryte-authz)).

| Request | Permission | Order of checks |
|---|---|---|
| claim | `node.jobs.run` | The grant, held at all whatever the scope, first among the grant checks. Which jobs the node may run is decided per job at [placement](#placement). |
| start | `node.jobs.run` | First held at all, before the attempt is looked up, so a node without it gets the same 403 for any attempt. Then ownership (`not_found`, `not_own`), then the grant against the job's class and the node's roster labels, then capacity. |
| heartbeat | `node.heartbeat`; and `node.jobs.run` for each listed offer it would start | `node.heartbeat` first among the grant checks; then, per listed offer, as for a start. |
| result | `node.results.report` | The grant, held, before the attempt is looked up; then ownership. |
| metrics report | `node.heartbeat` | The grant, held, first among the grant checks; then the report against the node's held one ([Worker reports](#worker-reports)). |
| cancel | `jobs.cancel` | Ownership first (`not_found`), then the grant against the job's class and `own`. |
| status reads | `jobs.status.read` | Ownership first (`not_found`), then the grant against the job's class and `own`. A listing first checks the grant is held at all. |
| submit | not evaluated here | The workers and the vault evaluate `jobs.submit`, whose condition depends on tier ceremonies. The payload must be a sealed box whose header parses ([Recipients](#recipients)). |
| prekey publication | none: the node's own signature (`prekey-signers`) | An active `node` identity's identity signature alone ([Prekeys](#prekeys)). |
| directory read | `roster.read` | The grant, held, first among the grant checks ([The directory](#the-directory)). |
| tuning | `schedule.tuning.write` | The grant, with the signer's presence signature (its floor is `device`), first among the grant checks; then the checks in [Tunable values](#tunable-values). |
| policy read | `policy.read` | The grant, held, first among the grant checks. |

A refusal for grants or ownership changes nothing, except at start. There a refusal after the attempt was found, for an offer that was still standing, ends the attempt as `abandoned` and requeues the job: it never ran. No retry is counted. The reason depends on what refused it:

- The grants deny the job (403 with the evaluator's reason): `start_not_permitted`.
- The node's live attempts, this one among them, no longer fit its capacity (HTTP 409). Capacity is what the node last reported, capped by its `capacity_caps` in the roster the start was checked against, in the dimensions [placement](#placement) checks. If they exceed the node's own report, the HTTP reason and the attempt's end reason are both `over_capacity`. If they would fit the node's report and only the roster's caps refuse them, the HTTP reason is `roster_cap_exceeded` and the end reason `start_not_permitted`.

`start_not_permitted` is not held against the node: it does not count toward [excluding](#limits-on-what-a-node-holds) it from the job, and placement under the same roster and report will not offer it to that node again. Nor is a node's `refused` with the reason `clock_refused`, which says only that its clock refuses new work ([time.md](time.md#in-the-coordinator-and-the-worker)): the attempt ends `abandoned` with that reason, the job is requeued at once with no retry counted, and the node may be offered it again once it claims. These count toward a threshold of their own: a node that refuses one job for its clock `clock_refusals_exclusion_threshold` times (3 by default, [Coordinator settings](../operations.md#coordinator-settings)) is excluded from it, and `clock_refusals_repeated` is raised. An honest worker sends one at most each time its clock refuses work, so it rarely gets there: with the default, only across three separate times its clock refused. `over_capacity` is the node's own doing, so it counts toward exclusion like a lapsed offer; a node that keeps reporting too little for what it claims is excluded from the job, which then goes to another node. A heartbeat that lists such an offer is answered `withdrawn`, with the same effect, judged against the capacity that heartbeat reports; listed offers are judged in the order listed, each counting the offers still held after those before it. A running attempt is not re-checked: revoking a grant or lowering a cap does not stop work already started.

A worker must therefore report stable, allocatable capacity: what it is configured to give to jobs, not live free memory. A report that dips below what the node has already claimed costs it offers, and three dips on one job exclude it from that job. If every eligible node dips, the job waits until its spec expires. `over_capacity` ends are recorded on the attempt, so they can be counted per node.

Revoking a node's other grants has effects of its own, so drain a node (let its running attempts finish and stop it claiming) before revoking them:

- Without `node.heartbeat`, its heartbeats are refused, so it goes suspect and then lost ([Node liveness](#node-liveness)). Its unstarted offers are abandoned as `node_suspect`, which counts toward [excluding](#limits-on-what-a-node-holds) it from those jobs (held `side_effects` offers end `outcome_unknown` once it is lost), and its running attempts are `lost`.
- Without `node.results.report`, its results are refused and never recorded. Its running attempts run on until their [runtime deadline](#runtime-deadline) and end as `runtime_exceeded`: retried if `idempotent` or `checkpointed`, `outcome_unknown` if `side_effects`.

Reads (`getJob`, `listJobs`, `getSchedulingTuning`) are not signed individually; they belong to an encrypted session, which identifies the peer. Outside a session, reads are refused with `session_required` (HTTP 401); inside one, each is answered for the session's peer by the same handler and checks ([session.md](session.md#over-the-api)). Each read is authorized and answered under one roster, the one held when the queue takes it. Only the queue replaces the roster, so this always held; the policy read also checks that the roster it was authorized under is still held before it computes the policy in force, refusing as `roster_changed` otherwise, a check that can fail only should the roster ever be replaced outside the queue.

## Jobs

| State | Meaning | Terminal |
|---|---|---|
| `queued` | Waiting for a node. | |
| `assigned` | Offered to one node, not yet started. | |
| `running` | Started by its node. | |
| `cancel_requested` | The submitter canceled it while running or while its offer was [held](#offers-that-lapse), or its spec expired while held; its node is told to stop. | |
| `succeeded` | | yes |
| `failed` | Failed on its own, or ran out of retries. | yes |
| `canceled` | | yes |
| `expired` | The spec expired before the job started. | yes |
| `outcome_unknown` | A `side_effects` job whose run was interrupted. Waits for the operator. | no |

Terminal states never change; the database refuses it as well. `outcome_unknown` is not terminal: a late result from the job's node resolves it (see [Fencing](#fencing)), and later the operator will.

## Attempts

Every offer of a job to a node is an attempt, numbered from 1 per job. A job has at most one live attempt (`offered` or `running`) at a time; the database enforces it.

| State | Meaning |
|---|---|
| `offered` | Offered to the node in answer to a claim. |
| `running` | The node acknowledged the offer and started the job. |
| `succeeded`, `failed`, `canceled` | Ended as the node reported. An `infrastructure_failure` report ends the attempt as `failed`. |
| `abandoned` | Offered, never started: the offer timed out, the node went suspect, the spec expired, the node's grants or caps no longer let it start the job, or the job exceeded the capacity the node reported. |
| `refused` | The node refused the job before starting it. |
| `lost` | The coordinator stopped tracking it: the node was lost while it ran (or while holding a side-effects offer), or it ran past its [runtime deadline](#runtime-deadline). |

Ended attempts never change, except that a `lost` attempt of an `outcome_unknown` job takes its node's late result once.

### Offer, then start

A node asks for work with a `job-claim`. The coordinator answers with an offer (the job id, the attempt number, the exact job-spec bytes and the offer's expiry) or HTTP 204 when nothing fits within the claim's wait. When the coordinator is stopped (SIGTERM or Ctrl-C), a claim still waiting gets HTTP 204 at once, so the stop is not held up by the claim's wait. A claim whose connection closes while it waits is withdrawn at once and is never offered a job, so a node that stops mid-claim does not hold one back until the offer lapses. The node verifies the job spec itself, then either acknowledges with `attempt-start` and only then starts the job, or reports `refused`.

**Worker contract.** A worker runs an attempt only once the coordinator has told it `started`: an `attempt-start` answered with HTTP 200, or a heartbeat reply of `started` for that attempt. Listing an offer in a heartbeat asks to start it and is never a violation in itself. A result (anything but `refused`) for an attempt the node was never told `started`, or was told `withdrawn`, shows it ran the attempt anyway: a protocol violation (see [Offers that lapse](#offers-that-lapse)). A worker told to `stop` an attempt it never ran answers with a `refused` result.

An offer not started within the offer timeout (60 s) lapses. An `idempotent` or `checkpointed` job is abandoned and requeued at once; a `side_effects` job is held (below). A start that arrives after the offer expired is refused with `offer_expired`; one that arrives after the spec expired is refused with `job_expired` and the job expires. A start for an attempt that is no longer offered is `stale_attempt`.

A refusal ends the attempt as `refused`, requeues the job, and records the node: that node is never offered the job again.

A heartbeat that lists an offer the node holds asks to start it. While the offer stands, the reply is `started` (reason `started_by_heartbeat`). If the offer has lapsed, an `idempotent` or `checkpointed` job is requeued as for an offer timeout and the reply is `withdrawn`; a held `side_effects` offer is started late (below). If the spec has expired, the job expires, the attempt is fenced as superseded, and the reply is `withdrawn`.

### Offers that lapse

A node whose request to start was in flight as its offer lapsed, or that ran a job against the worker contract, could otherwise see a `side_effects` job offered again and run twice. So a `side_effects` offer that has lapsed, or whose node is suspect, is held: it gets no definite outcome until its node's next heartbeat signed after the claim that drew it (below). While it is held, a cancel moves the job to `cancel_requested` and waits, and the spec's expiry is not applied. Then, whichever happens first:

| What happens first | Then |
|---|---|
| The node's next heartbeat signed after the claim does not list it | It never ran. With a cancel pending, the job is `canceled` (also when the spec has expired too); with only the expiry pending, `expired`; otherwise, if the offer has lapsed, it is abandoned (`offer_timed_out`) and requeued, the lapse counting toward [exclusion](#limits-on-what-a-node-holds). |
| The node's next heartbeat lists it, nothing pending | A late start: the reply is `started`, and the job runs and is tracked as normal (`started_by_heartbeat`). No violation is recorded. |
| The node's next heartbeat lists it, a cancel or the expiry pending | The reply is `stop` (`canceled` with the signed cancel, which wins if both are pending, or `job_expired`). The job is `cancel_requested` (reason `spec_expired` for the expiry) and the attempt is tracked as `running` from then, so the [runtime deadline](#runtime-deadline) bounds the wait; the node was never told `started`. A `refused` result from the node means it never ran: the job ends `canceled` or `expired`, whichever was pending. A cancel that arrives after a `job_expired` stop is kept and wins: the next heartbeat carries it as `stop` (`canceled`), and a refusal then ends the job `canceled`. A start request is never acknowledged now: it is refused as `stale_attempt`, and since it shows the node never ran the attempt, the job ends `canceled` or `expired`. Any other result, or the deadline, follows the [transitions](#transitions) for `cancel_requested`, and any result but `refused` is a violation (below). |
| A start, with a cancel pending | Refused as `stale_attempt`; it never ran, so the job is `canceled`. |
| A refusal, with a cancel pending | The job is `canceled`, not requeued. |
| A start or a refusal otherwise | As for any offer: a start after the spec expired is refused with `job_expired` and the job expires. |
| The node is lost | Nobody can say whether it ran: the attempt is `lost` and the job `outcome_unknown` (`node_lost`), open to a late result. Since the node was never told `started`, that may be `refused` ([late refusal](#late-refusal)). |

Only a heartbeat signed after the claim that drew the offer says the node does not hold it. One signed before, held in transit past the offer's timeout, or a copy of an earlier one, was signed before the node could have had the offer, so leaving it out shows nothing: such a heartbeat is taken as usual and leaves the offer held. Both times come from the node's own clock, so they compare. The coordinator keeps no claim's time with its attempt; instead it holds the heartbeat to the latest `issued_at` of every claim and heartbeat it took from the node ([time.md](time.md#claims-and-heartbeats-signed-before-a-reset)), which the claim that drew the offer raised, and lets it decide the node's held offers only when it was signed later. Later means by a whole second, since the order within one second is unknown. A claim signed after the heartbeat, or one in the same second, puts the decision off to the node's next heartbeat, usually 15 s on. After a reset of the coordinator's mark, a node that ran ahead with it signed its claims at the ahead time, so its heartbeats taken below its floor decide none of the offers those claims drew until its clock passes them: about as long as it ran ahead, which may be days. Meanwhile a submitter's cancel waits and the spec's expiry is not applied. The coordinator cannot decide them by when it made them either, since its quarantine rewrote `offered_at` to the new time ([time.md](time.md#quarantine)). The way out is the one for a node that ran ahead for long: enroll it under a new id ([time.md](time.md#claims-and-heartbeats-signed-before-a-reset)). The old node then goes lost, and the job ends `outcome_unknown` (`node_lost`), where the operator can resolve it. A heartbeat signed after the claim but before the offer reached the node, as when the claim waited for work, still decides the offer: nothing the coordinator holds tells when the node received it.

A cancel for a `side_effects` offer that still stands, with its node alive, cancels it at once, as for any offer. `idempotent` and `checkpointed` offers are never held: they are requeued as soon as they lapse or their node goes suspect.

#### Late refusal

An `outcome_unknown` job whose lost attempt was never told `started` (a held or standing offer lost with its node, or an attempt stopped before it was ever started that then passed its runtime deadline) may still be resolved by its node's `refused`. The coordinator takes it on the node's signed word that the attempt never ran, and stores the signed `refused` on the attempt. With a cancel pending the job is `canceled`; if the spec has expired (including an expiry stop), `expired`; otherwise it is requeued, which is safe because the job never ran. It is not counted as a retry, and the node is never offered the job again, as for a refusal before start, unless its reason is `clock_refused`. All three carry the reason `late_refusal`. Any other late result from a node never told `started` is still recorded as `started_without_acknowledgment`.

A node that was told `started` may have run the attempt, so its `refused` is taken only once the spec has expired by the coordinator's clock, and only with the reason `job_expired`. A worker refuses to begin an attempt past the spec's expiry, beyond the clock tolerance, whatever the coordinator answers ([worker.md](worker.md#running-an-attempt)), so its refusal then says it never began. Taken, it ends the job, `canceled` whenever a cancel is pending: an `outcome_unknown` job whose lost attempt it is ends `canceled` or `expired`, both `late_refusal`; a `running` job ends `expired` (`refused_by_worker`); a `cancel_requested` one ends `canceled` (`canceled_by_submitter`). Such a job is never queued again on the word of a node told `started`. Before the spec expires, or with any other reason, a `refused` from a node told `started` is `outcome_not_allowed`.

A result other than `refused` for an attempt its node was never told `started` (a live or lapsed offer, or one withdrawn, canceled or lost before it started) is a protocol violation, whether or not the result can be taken: logged on the node as `started_without_acknowledgment`, once per attempt, and raised as an alert for the operator. Listing an attempt in a heartbeat is never a violation in itself.

### Runtime deadline

A running attempt is overdue once it has run longer than its job's `max_runtime_seconds` plus the runtime grace (300 s), plus the time the coordinator's clock refused new work while it ran ([time.md](time.md#in-the-coordinator-and-the-worker)). After a coordinator start that could not tell time that passed from a step, that time includes how long the coordinator was stopped, so this backstop is pushed out by the downtime as well; the worker still holds the attempt to `max_runtime_seconds` itself, on its own monotonic clock ([worker.md](worker.md#running-an-attempt)). The sweep then treats it as an infrastructure failure of that attempt (`runtime_exceeded`): the attempt is `lost`, and the job is retried with back-off if `idempotent` or `checkpointed`, `outcome_unknown` if `side_effects` (never re-run), or `canceled` if a cancel was pending. A node that keeps heartbeating attempts it never finishes therefore cannot hold them, or its share of the live-attempt limit, beyond the deadline. Its attempt is fenced only once a newer attempt exists or the job is terminal; for `outcome_unknown`, its late result still resolves the job.

A job read gives each `running` attempt `settles_by`, when the coordinator expects to have settled it should its worker report nothing: `started_at` plus `max_runtime_seconds`, the time refused above, the runtime grace and one sweep interval. No other attempt has it. It is computed when read, from the values then in force, so a later change to the grace or the sweep interval moves it, as does a time the clock refuses work, which adds to the time refused; and a sweep under load may settle the attempt a little after it: it is when to expect the job settled, not a promise. Whoever may read the job sees it, without `policy.read`.

A node must have sent a heartbeat and be alive to claim (`heartbeat_required`). After a reset of the coordinator's clock mark, a claim or heartbeat signed no later than the latest the coordinator took from its node before the reset is refused `signed_before_reset` (HTTP 409), since it may be a copy whose replay record the clock that ran ahead pruned ([time.md](time.md#claims-and-heartbeats-signed-before-a-reset)).

A node whose clock the coordinator stands `refused`, beyond its refuse limit, has its claims and starts refused `clock_offset_exceeded` (HTTP 403), with the reading; one it has not yet measured since it started, `unmeasured`, is offered nothing, and its claim waits ([time.md](time.md#limits)). The move into `refused` ends the node's waiting claims with no work and its unstarted offers, `clock_offset`, but a held `side_effects` offer, which waits for the node's next heartbeat as [above](#offers-that-lapse); what it runs goes on.

### Limits on what a node holds

| Limit | Default | Effect |
|---|---|---|
| Waiting claims per node | 1 | A newer claim replaces the node's oldest waiting one, which ends with HTTP 204. |
| Unstarted offers per node | 4 | A node holding this many is offered nothing more until it starts or loses one. |
| Lapsed offers before exclusion | 3 | A node that let this many offers of one job lapse (timed out, abandoned when it went suspect, or refused at start as `over_capacity`) is never offered that job again. |
| Clock refusals before exclusion | 3 | A node that refused this many offers of one job with `clock_refused` is never offered that job again. A coordinator setting, `clock_refusals_exclusion_threshold`, not a tunable value. Counted apart from lapsed offers, so with the defaults a node can bounce one job at most four times, two lapses and two clock refusals, before it is excluded. |
| Running attempts | the runtime deadline | An attempt past its deadline is taken back ([runtime deadline](#runtime-deadline)). |

## Transitions

Every change is one row in the job's history, with the time, the states, the attempt and node when there is one, and a reason. The history is append-only: the database refuses to change, delete or replace an event. Events that do not appear here do not apply in that state, and the request is refused.

| From | Event | To | Reason |
|---|---|---|---|
| (new) | accepted | `queued` | `submitted`, or `submitted_under_development_key` under a development roster |
| `queued` | offered to a node | `assigned` | `offered` |
| `queued` | submitter no longer active in the roster, found when placing | `canceled` | `submitter_not_active` |
| `queued`, `assigned` | spec expired | `expired` | `spec_expired` |
| `queued`, `assigned` | cancel | `canceled` | `canceled_by_submitter` |
| `assigned` | started | `running` | `started` |
| `assigned` | listed by its node in a heartbeat while the offer stands | `running` | `started_by_heartbeat` |
| `assigned` (`side_effects`, offer held) | listed by its node in a heartbeat after the offer lapsed | `running` | `started_by_heartbeat` |
| `assigned` (`side_effects`, offer held) | node lost | `outcome_unknown` | `node_lost` |
| `assigned` (`side_effects`, offer held) | cancel | `cancel_requested` | `cancel_requested` |
| `cancel_requested` (`side_effects`, stopped after the spec expired) | cancel | `cancel_requested`, now holding the cancel | `cancel_requested` |
| `assigned` (`side_effects`, offer held) | listed by its node in a heartbeat after the spec expired | `cancel_requested` | `spec_expired` |
| `cancel_requested` (`side_effects`, offer held or stopped) | its node never ran it: not listed in its next heartbeat signed after the claim, a start, or a refusal, with a cancel pending | `canceled` | `canceled_by_submitter` |
| `cancel_requested` (`side_effects`, stopped after the spec expired) | a start or a refusal from its node | `expired` | `spec_expired` |
| `assigned` | offer timed out | `queued` | `offer_timed_out` |
| `assigned` | node suspect | `queued` | `node_suspect` |
| `assigned` | start, or a heartbeat listing the offer, that the node's grants or only its roster caps do not allow | `queued` (not a retry) | `start_not_permitted` |
| `assigned` | `refused` with the reason `clock_refused` | `queued` (not a retry) | `clock_refused` |
| `assigned` | its node's clock standing moved to `refused` (an offer not held), or a start, or a heartbeat listing the offer, while it is | `queued` (not a retry) | `clock_offset` |
| `assigned` | start, or a heartbeat listing the offer, beyond the capacity the node itself reports | `queued` (not a retry) | `over_capacity` |
| `assigned` | refused | `queued` | `refused_by_worker` |
| `running` | cancel | `cancel_requested` | `cancel_requested` |
| `cancel_requested`, holding a cancel | a cancel issued later than the one held | `cancel_requested`, now holding the newer cancel | `cancel_requested` |
| `running`, `cancel_requested` | result `succeeded` | `succeeded` | `succeeded` |
| `running`, `cancel_requested` | result `failed` | `failed` | `job_failed` |
| `running` | result `canceled` | `canceled`; `outcome_unknown` if `side_effects` | `canceled_by_worker` |
| `cancel_requested` | result `canceled` | `canceled`; `outcome_unknown` if `side_effects` | `canceled_by_submitter` |
| `running` | result `infrastructure_failure`, node lost, or runtime deadline passed | see below | `infrastructure_failure`, `node_lost` or `runtime_exceeded` |
| `cancel_requested` | result `infrastructure_failure`, node lost, or runtime deadline passed | `canceled`; `outcome_unknown` if `side_effects` | `infrastructure_failure`, `node_lost` or `runtime_exceeded` |
| `outcome_unknown` | late result `succeeded`, `failed` or `canceled` from the node of its lost attempt | that outcome | `late_result` |
| `outcome_unknown` | late `refused` from the node of its lost attempt, never told `started` | `canceled` if a cancel was pending; `expired` if the spec has expired; otherwise `queued` (not a retry) | `late_refusal` |
| `outcome_unknown` | late `refused`, reason `job_expired`, from the node of its lost attempt, told `started`, after the spec expired | `canceled` if a cancel was pending; otherwise `expired` | `late_refusal` |
| `running` | `refused`, reason `job_expired`, from its node, told `started`, after the spec expired | `expired` | `refused_by_worker` |
| `cancel_requested`, holding a cancel | `refused`, reason `job_expired`, from its node, told `started`, after the spec expired | `canceled` | `canceled_by_submitter` |

An infrastructure failure of a running job:

| Retry safety | Retries left, and the spec outlives the back-off | To | Reason |
|---|---|---|---|
| `side_effects` | any | `outcome_unknown` | the cause |
| `idempotent`, `checkpointed` | yes | `queued`, not offered before the back-off ends | the cause |
| `idempotent`, `checkpointed` | no retries left | `failed` | `retries_exhausted` |
| `idempotent`, `checkpointed` | the spec expires during the back-off | `failed` | `expired_before_retry` |

`checkpointed` jobs are retried like `idempotent` ones; resuming from the checkpoint is the worker's part. A job's own failure is never retried in M0.

## Placement

When a node claims, the coordinator places against the roster it holds at that moment, never the one a waiting claim arrived under. A queued job whose submitter is no longer active in that roster is canceled (`submitter_not_active`), but only if the roster is at least as new as the one the job was accepted under; an older roster leaves the job alone.

The coordinator considers every `queued` job whose back-off has ended and whose spec has not expired. A job fits the node when:

- the node is one of the job's [recipients](#recipients): the job's payload is sealed to it,
- the node's grants allow it to run the job: `node.jobs.run` covering the job's class and at least one of the node's roster labels ([grants.md](grants.md)),
- the node has not refused it, nor let its offers lapse too often ([limits](#limits-on-what-a-node-holds)),
- the coordinator has heard from the node since it started, and stands its clock neither `unmeasured` nor `refused` ([time.md](time.md#limits)),
- every label it asks for is one of the node's labels **in the roster** (never the node's own claim),
- its memory, GPUs and macOS VM slots fit in the node's capacity, less what the node's live attempts hold, and
- its submitter is below the live-attempt limit, if limited.

The node's capacity is, per dimension, the lower of what its last heartbeat reported and its `capacity_caps` in the roster ([roster.md](roster.md#identities)); an optional cap that is absent leaves that dimension as reported. The reported capacity is stored as reported. The roster requires memory and CPU caps on every node; should a node have none, it is offered no work. A cap lowered below what the node's live attempts hold leaves nothing free, and an offer it no longer fits is refused at start ([What the coordinator checks](#what-the-coordinator-checks)).

Of the jobs that fit, the node is offered the one with the most urgent band, then the earliest submission, then the lowest job id (byte order). The order uses integers only; nothing is random, so two implementations make the same choice.

Waiting claims are woken when work is queued or requeued, or capacity or a limit is freed (a cancel, a start, a result, an expiry, a tuning). Nothing wakes them when a retry's back-off ends: the job is found by the next claim after it.

## Per-identity limits

Every submitter except an operator device is limited, by default, to 20 jobs `queued` at once (further submissions are refused with `quota_exceeded`, HTTP 429) and 2 live attempts (further jobs wait). An object whose job is already queued is answered with that job even at the limit.

## Fencing

Each heartbeat lists the attempts the node has started or asks to start, at most 256; duplicates are ignored (more is `invalid_body`). The reply answers every listed attempt, in the order listed:

| Reply | When |
|---|---|
| `started` | Run it: an offer this heartbeat started ([Offer, then start](#offer-then-start)), or an attempt already started that the node may carry on with. |
| `withdrawn` | Do not run it: the node was never told `started` and the attempt is no longer offered (it lapsed, was superseded, canceled or expired). Nothing is stopped, since nothing should be running. |
| `stop` | Stop it, for the reason given below. |

The coordinator stops work on its own word only where a newer attempt exists, the job is terminal, or the attempt is another node's:

| Stop reason | When | Logged |
|---|---|---|
| `unknown_attempt` | No such job or attempt. | no |
| `not_assigned_to_node` | The attempt belongs to another node. | on the reporting node, once per attempt (`fenced_not_assigned_to_node`); never in the other job's history |
| `superseded` | A newer attempt of the job exists, or the job is terminal. (For an attempt never started, the reply is `withdrawn`, logged the same way.) | in the job's history, once per attempt (`fenced_superseded`), state unchanged |
| `canceled` | The job is `cancel_requested`. Carries the newest signed cancel the submitter sent, which the worker verifies before stopping. | |
| `job_expired` | The job is `cancel_requested` because its spec expired while its offer was held. The worker checks the spec's own expiry before stopping. | |

A worker told to stop an attempt it never ran answers with a `refused` result.

Anything else started is left running (`started`). In particular, the coordinator never stops the latest attempt of an `outcome_unknown` job, and stops a lost attempt of a requeued job only once a newer attempt exists. The worker is what bounds such an attempt: it begins one only while the spec is fresh on its clock, and refuses it once the spec has expired beyond the clock tolerance ([Late refusal](#late-refusal)). So no job begins after its spec's `expires_at` plus the 120 s tolerance on its worker's clock, and none runs more than `max_runtime_seconds` after it begins. On the coordinator's clock that is about `expires_at` plus 360 s: a worker's heartbeat is taken, and its reply received, while the worker's clock is up to 240 s behind the coordinator's (the heartbeat's 120 s lifetime and the 120 s tolerance), and a worker's start gate does not hold back a recovered attempt. The node of a lost attempt of an `outcome_unknown` job may still report its result: `succeeded`, `failed` or `canceled` moves the job to that outcome (`late_result`) and stores the signed result on the attempt; `infrastructure_failure` is `outcome_not_allowed`, and so is `refused` unless the node was never told `started` or the spec has expired ([late refusal](#late-refusal)).

Attempts a heartbeat does not list are left alone: their results may still be on the way.

## Node liveness

The thresholds below are the defaults ([Tunable values](#tunable-values)).

| State | After | Effect |
|---|---|---|
| alive | a heartbeat | May claim. |
| suspect | 60 s without a heartbeat | Its offers are abandoned and the jobs requeued, except `side_effects` offers, which stay [held](#offers-that-lapse). Running attempts continue. |
| lost | 180 s without a heartbeat | Its running attempts are `lost`: an infrastructure failure. Its held `side_effects` offers are `lost` and their jobs `outcome_unknown`. |

Silence is measured from the latest of the last heartbeat, the coordinator's own start, and the end of the latest time its clock refused new work ([time.md](time.md#in-the-coordinator-and-the-worker)), so neither a coordinator restart nor a refusal, during which every heartbeat is answered 503, makes every node suspect or lost. A heartbeat issued before the last one accepted is `stale_heartbeat`, except once after a [clock reset](time.md#delivery) of its node: the first heartbeat whose `clock` names, as `applied_reset`, a reset of its node the coordinator holds is accepted, since the heartbeats before the reset were signed by a clock ahead of true time. After a reset of the coordinator's own mark, a heartbeat below its node's floor is also taken only when that reset was signed since the coordinator's was applied, and the heartbeat too ([time.md](time.md#claims-and-heartbeats-signed-before-a-reset)).

**A node whose clock was set back.** A worker whose clock is set back is `holding` its mark, within its guard's backwards limit, or `behind` it, past the limit ([time.md](time.md#states)). Either way it keeps heartbeating, signed at what its clock reads, so each heartbeat is `stale_heartbeat` until its clock passes the last one taken; a node `behind` claims nothing meanwhile, and one `holding` claims on. Such a heartbeat still counts toward its node's liveness when its signed `clock` reports `holding` or `behind` a `high_water` at or past the `issued_at` of the last heartbeat taken: the mark shows the node's own guard had read a time at or past that heartbeat's, and this one was signed earlier. It is refused all the same, and its refusal carries what any `stale_heartbeat` refusal carries. It only restarts the node's silence:

- the node keeps its liveness: an alive node stays alive and a suspect one is not lost, but a suspect node is alive again only with a heartbeat taken, which reconciles its attempts as after any suspicion. A node already lost stays lost until a heartbeat is taken, and its set-back heartbeats count for nothing: they are not counted or logged, and leave the time it was last heard from as it was;
- its capacity, the attempts it lists, the `issued_at` of its last heartbeat taken, which later heartbeats are judged against, and its latest request ([time.md](time.md#claims-and-heartbeats-signed-before-a-reset)) are left as they were; no held offer ends and nothing is answered;
- it feeds no clock offset estimate or standing ([time.md](time.md#readings)), and records no reset report.

It is recorded against replay in the same transaction, so a copy is `replayed` and counts for nothing. After a reset of the coordinator's own mark, one at or below its node's floor counts for nothing either, since it may be a copy whose replay record the clock that ran ahead pruned. A heartbeat reporting another state or a lower mark is refused as before and counts for nothing. Each such heartbeat is counted in `node_heartbeats_credited_total`, with `basis` `mark`, and logged as `node_heartbeat_credited` ([operations.md](../operations.md#coordinator-metrics)). One whose credit cannot be recorded, as when the store fails, is counted in `node_heartbeat_credit_failures_total` and logged as `heartbeat_credit_failed`, and is refused `stale_heartbeat` all the same, with what that refusal carries. One that expires between its check and the credit gets nothing, and is no failure.

This covers a worker set back by up to about 240 s, as long as it keeps heartbeating: a heartbeat lasts 120 s, and is fresh until 120 s after it expires by the coordinator's clock. One set back further has every heartbeat refused `expired`, which counts toward its node's liveness only as below. So is a worker that crashed and restarted set back, when the mark it wrote last is lower than its last heartbeat taken, which it can be by up to 30 s ([time.md](time.md#the-mark)): its heartbeats report that lower mark. So does a worker whose forward step it vetoed ([time.md](time.md#forward-steps)): while it was `unconfirmed`, the coordinator took its heartbeats, signed ahead, but its mark stayed on the old timeline. Once its clock is corrected, it is `ok`, with a mark below the last heartbeat taken, and its heartbeats are stale for as long as the step it vetoed. That is at most about 120 s, since a heartbeat signed further ahead is refused `not_yet_valid`. With `node_lost_after_seconds` near its 60 s lowest, such a node can be taken for lost.

**A heartbeat refused for its time.** A worker set back further than that has every heartbeat refused `expired`, and one ahead by more than the 120 s clock tolerance has every heartbeat refused `not_yet_valid`, each before anything of its body is read. Such a heartbeat still counts toward its node's liveness, and toward nothing else, when all of these hold:

1. It came in a request frame of a session the coordinator itself answers, not one routed or relayed through it.
2. That frame is recent: it opened no more than 240 s, a heartbeat's 120 s life and the 120 s tolerance, after the frame of the session before it, by the coordinator's monotonic clock ([session.md](session.md#liveness)). No setting changes the 240 s.
3. Every signature of the heartbeat verified under the roster held as it was checked, as a refusal for its time shows, and its signer is the session's peer.
4. That roster is still the one held, and lists the peer as an active, unexpired node holding `node.heartbeat` now. A session lives on past its peer's `expires`, so this is checked again rather than read from the session.
5. The node is known, from a heartbeat taken, and not lost.

Nothing is read of such a heartbeat but its signed header and its signers: no capacity, attempts, clock reading, offset sample or reset report. It only restarts the node's silence, as a credit on a mark does above: a suspect node is not lost, but is alive again only with a heartbeat taken; its standing, latest request, `issued_at` of its last heartbeat taken and clock offset estimate are left as they were; no reset is reported or relayed; nothing is stopped, canceled, offered or answered; and the refusal is the same, with what it carries, whether or not the heartbeat was credited. A copy of its frame is refused by the session before the request is read, so it counts for nothing. Each such heartbeat is counted in `node_heartbeats_credited_total` with `basis` `session`, and logged as `node_heartbeat_credited`; one whose credit cannot be recorded is a failure as above.

A node that would be lost but for heartbeats counted on either basis, silent past `node_lost_after_seconds` since the last heartbeat taken, raises `node_liveness_credited` once, until a heartbeat is taken from it or it is lost ([operations.md](../operations.md#nodes-alive-on-credits)). What these credits leave uncovered:

- A node with no session open gets none. A session opens only with a fresh hello, so a worker restarted while its clock is off, or one whose session ended, for a coordinator restart, its maximum age (12 hours by default) or a roster change among others, has its node suspect and lost on time.
- A node kept alive this way hears no stop or cancel, which reach a worker only in the answer to a heartbeat taken ([worker.md](worker.md#heartbeat-replies)), and is offered no work.
- Its results are refused for their time as well once its clock is ahead by more than 120 s, or set back by more than about 720 s, a result's 600 s life and the tolerance: what it runs then reports nothing until its clock is corrected.

The coordinator's reply to a heartbeat carries `clock`: when it received the request and when it replied, by its raw clock, in Unix milliseconds. So does a refusal that carries rosters ([Rosters](#rosters)), given only once the heartbeat's signatures verified. The node's next heartbeat echoes the reply it got, and the coordinator measures the node's clock from the exchange ([time.md](time.md#measurement)). It measures only: no heartbeat, claim or start is refused for the offset yet.

The coordinator applies time-based changes (liveness, then spec expiry, so a [held](#offers-that-lapse) offer is judged by its node's current liveness; then offer timeouts, runtime deadlines and log retention) every sweep interval, and checks expiry again when a node starts an attempt.

## Worker reports

A node's signed `node-metrics` ([job-spec.md](job-spec.md#node-metrics)) is checked as every node request is, and changes nothing in the database but its replay record. Past the checks above, the coordinator compares it with the report it holds for the signer: one of the same run (`run_id`) no later by `sequence` is refused with 409 `stale_report`, before it is recorded against replay, and one of another run replaces it. Then it keeps the samples the catalog holds, drops and counts the rest, and holds the report in memory in place of the node's last, with its signed bytes. Reports are the worker's totals, never deltas, and authorize nothing; how they are capped, aged, exported and verified is in [metrics.md](metrics.md#worker-reports). Every report is counted in `node_metrics_reports_total{result}`; a refusal once the report's signature verified is logged as `metrics_report_refused` with its node, and one before it is only counted, so no unauthenticated request writes a line ([operations.md](../operations.md#worker-metrics)).

## Rosters

The coordinator holds the fleet's roster chain from version 1 and the newest checkpoint for its current roster ([roster.md](roster.md#persistence-and-catch-up)). It loads and re-verifies both at start, against `fleet-trust.json` in its state directory, and refuses to start without the file or when the stored chain fails ([operations.md](../operations.md#coordinator-state)).

**Publishing.** The vault publishes each roster and checkpoint with `PUT /roster` and `PUT /roster/checkpoint`: one signed object each, exact bytes, at most 1 MiB and 64 KiB (413 beyond). The authority is the object's own signers, by the roster rules, not a grant (`roster-signers` in the [registry](../permissions.md#x-cerebryte-authz)). Rosters are sent in order: the first is checked against the trust file's anchor, and each later one must name the coordinator's current version in its header, so one published ahead of a missing version is refused as `not_based_on_current_roster` (409) until that version is sent. Once the roster's signatures verified, the problem's `detail` starts with `ahead` for such a roster and `behind` for one based on an older roster, which must be signed again, and names the version held; for a roster refused before that, it names no version. Both answer 200 with the coordinator's roster state: version, content hash (hex), epoch, whether it was accepted under the development key, and the checkpoint's `issued_at` when one is held for the current roster.

| Answer | When |
|---|---|
| 200 | Accepted, or the exact bytes of a roster or checkpoint already stored (a repeat: nothing changes). An older checkpoint for the current roster is accepted but the newer one is kept |
| 400 | Structure or body: the roster's structural reasons ([roster.md](roster.md)); `invalid_roster_hash` and the body reasons for a checkpoint; `not_yet_valid`, `expired` (checkpoints only), `lifetime_too_long` |
| 401 | `invalid_signature`, `unknown_signer`, `development_signer_not_accepted`, `presence_signer_mismatch` |
| 403 | `signers_not_authorized`, `trust_mode_mismatch`, `anchor_mismatch`, `anchor_not_active`, `genesis_not_anchored`, `wrong_fleet`, `wrong_audience`, `stale_epoch`, `signer_not_active`, `signer_expired` |
| 409 | `not_based_on_current_roster`, `epoch_regressed`, `version_not_increasing`, `chain_broken`, `issued_before_predecessor`; `roster_not_current`, `roster_mismatch`; `replayed`, which includes a copy of a stored object with other signature bytes |
| 503 | `roster_stale` (a checkpoint naming a roster not yet published), `store_unavailable`, `replay_store_unavailable` |

Every refusal is logged and counted; one refused after its signatures verified also raises an alert (`roster_refused`, `roster_checkpoint_refused`), since a key the roster names made it, while anyone can send an object refused before that, or a copy of a genuine one, which raise none ([operations.md](../operations.md#observability)). A different roster at a version the coordinator holds also raises `roster_fork_detected`: refused as `chain_broken` or `version_not_increasing`, as `invalid_engine_version` or `engine_too_old` when the chain checks would have shown either, or as `not_based_on_current_roster` or `replayed` when signed by a vault node and a console of the current roster (any identity can sign an object refused that early); and so does a checkpoint by a vault node refused as `roster_mismatch` or `replayed` because it names another roster at a version held.

**Adopting a roster**, inside the queue, in this order: the roster and its replay record are stored in one transaction, so memory is never ahead of disk; the coordinator switches to it and drops the checkpoint it held, since that names the previous roster; it recomputes the [policy in force](#the-policy-in-force), logging any setting moved; it cancels queued jobs whose submitter is no longer active (`submitter_not_active`, as [placement](#placement) would), except that one whose spec has already expired ends `expired` (`spec_expired`), as the sweep would end it; and it wakes waiting claims, which the new roster's grants, labels or caps may now place. At start, the policy and the cancellation run once for the stored roster. A request checked before the adoption and taken by the queue after it is refused as `roster_changed` ([What the coordinator checks](#what-the-coordinator-checks), step 4).

**Delivery.** Every heartbeat reply carries:

| Field | Content |
|---|---|
| `rosters` | Every stored roster above the roster version in the heartbeat's header, as exact signed bytes, oldest first, within a 1 MiB budget but always at least one when any is newer. A node with no roster signs under version 0 and receives the chain from version 1 |
| `roster_version` | The coordinator's current version. A node still below it after applying `rosters` has more to fetch and may heartbeat again at once |
| `roster_checkpoint` | The newest checkpoint, when the coordinator holds one for its current roster. Sent in every reply, since the heartbeat does not say which the node holds |

A heartbeat refused after its signature verified (`signer_not_active`, `signer_expired`, `permission_not_granted` and the other grant denials, `stale_epoch`, `stale_heartbeat`, `replayed`, `roster_changed`) carries the same three fields in its problem body, but only when the coordinator's current roster lists its signer as an active, unexpired `node`, whatever roster the heartbeat was signed under. A suspended, revoked or expired node is told the reason alone: a roster is not served to an identity the fleet has taken out of service, which catches up once a roster reinstates it. The epoch is checked before the signer's standing, so this holds for a `stale_epoch` refusal too: a node taken out of service by a roster that also raised the epoch is refused as `stale_epoch`, with no rosters, rather than `signer_not_active`. A node behind an epoch rise, or with no roster yet (it signs under version 0 and epoch 0), is refused as `stale_epoch` and catches up the same way, then signs again under the new epoch. A refusal before the signature is verified carries none. A heartbeat outside its validity on the coordinator's clock, issued more than 120 s ahead of it or expired more than 120 s before it, carries none either, and is refused for its time (400 `not_yet_valid` or `expired`) instead of the reason found first. The epoch is checked before the time, so without this a captured heartbeat of any age, refused as `stale_epoch`, would fetch the rosters for ever, and a node whose clock is out of step would be told `stale_epoch` with no rosters to catch up from, rather than learning of its clock. A heartbeat signed under a roster newer than the coordinator's is `roster_stale` (503), with none.

A heartbeat reply also carries `prekey_id`, the id of the prekey the coordinator holds for the node, absent when it holds none ([Prekeys](#prekeys)), and, while the heartbeat's `clock` reports `behind`, `clock_reset`: a signed reset held for the node that replaces exactly the mark reported ([time.md](time.md#delivery)). A `stale_heartbeat` refusal carries the same `clock_reset` in its problem body, with the rosters.

**Staleness.** The coordinator acts on no work itself, so it refuses nothing on a stale roster ([permissions.md](../permissions.md#roster-staleness)). Each sweep it measures the age of its checkpoint and raises `roster_stale` once each time the age crosses 15 minutes or 24 hours, or when it holds a roster and no checkpoint for it.

**Relay admission.** When the current roster names a relay, the vault also publishes a `relay-admission` record of it with `PUT /relay/admission`: the list of the identities the relay admits, at most 1 MiB and 64 KiB (413 beyond), checked as [relay.md](relay.md#admission) says, with its statuses. The coordinator keeps the newest, exact bytes, written in one transaction with its replay record, and orders a record against the one held again inside that transaction, so of two published at once the later is held. Adopting a roster drops it in the transaction that stores the roster, since it names the previous roster. Each sweep raises `relay_admission_stale` once when the current roster names a relay and no unexpired record is held for it, from 120 s after the first roster naming a relay since a record was last held was adopted ([relay.md](relay.md#the-coordinator)).

## Repeats and idempotency

A signed object is accepted once. Sending the same object again, or a copy with different signature bytes (signatures are malleable), is a repeat:

| Object | A repeat |
|---|---|
| `job-spec` | Returns the existing job (HTTP 200 instead of 201). The same signer and unique id with different content is `conflicting_resubmission`. |
| `job-cancel` | Returns the job, if it is canceled or `cancel_requested`. Canceling an already canceled job with a new object also returns it. A `cancel_requested` job keeps the newest cancel: a new object issued later than the one it holds replaces it, and its node is relayed the new one from then on, so a cancel that expired before the node heard of it cannot block a later one; an object issued no later than the held one returns the job and changes nothing. A job `cancel_requested` only because its spec expired while held takes the new cancel ([Offers that lapse](#offers-that-lapse)). |
| `job-claim` | Returns the same offer while it stands. |
| `attempt-start` | Returns the job while the attempt is running. |
| `attempt-result` | Returns the job, if it is the result already recorded. |
| `heartbeat` | Refused as `replayed`. |
| `roster`, `roster-checkpoint` | The exact bytes already stored return the roster state; any other copy is `replayed` ([Rosters](#rosters)). |
| `relay-admission` | The record held, under any signature bytes, returns its state. An older copy is `stale_admission`, and only a copy of a record the quarantine dropped is `replayed` ([relay.md](relay.md#ordering-repeats-and-conflicts)). |

Anything else is refused as `replayed` (HTTP 409). A repeat is answered only while its signer is still active in the roster, and only under the roster it was checked against: one checked before a roster was adopted is refused as `roster_changed`, as a first copy is.

## Ownership

A submitter sees and cancels only its own jobs: another submitter's job is reported as `not_found` (HTTP 404), so job ids do not leak, before any grant is checked. One's own job that the grants do not allow is HTTP 403. A listing leaves out the jobs the grants do not allow; a page can then hold fewer jobs than its limit while more follow, and its cursor continues after the last job scanned. A node may start and report only its own attempts (`not_own`, HTTP 403).

A repeat is evaluated like the first object, and keeps the first object's presence. Before answering a repeat, the coordinator checks it again in full, its presence signature included, except for the replay lookup; a repeat whose presence signature does not verify is refused (`invalid_signature`). A client retrying a cancel under a `device` grant may therefore resend the same bytes. A repeat only ever answers with what the first object did, and is evaluated under the current roster, so it is never allowed more than the first object was.

## Tunable values

Every value below is tunable, within a hard safety range the engine enforces and within bounds the vault console sets in the roster ([roster.md](roster.md#scheduling-bounds)). An operator device tunes them with a presence-signed [`scheduling-tuning`](job-spec.md#scheduling-tuning) (`PUT /scheduling/tuning`); `GET /scheduling/tuning` returns the bounds, the current tuning and every value in force. A setting the roster does not bound is not tunable and stays at its default.

| Setting | Name | Default | Safety range |
|---|---|---|---|
| Retry back-off | `retry_backoff_seconds` | 30 s before the first retry, 120 s before the second | at most 10 steps, each 1 s to 24 h |
| Offer timeout | `offer_timeout_seconds` | 60 s | 10 s to 1 h |
| Longest claim wait | `maximum_claim_wait_seconds` | 25 s | 1 s to 120 s |
| Sweep interval | `sweep_interval_seconds` | 5 s | 1 s to 60 s |
| Node suspect | `node_suspect_after_seconds` | 60 s without a heartbeat | 30 s (two heartbeat intervals) to 1 h |
| Node lost | `node_lost_after_seconds` | 180 s without a heartbeat | 60 s (four heartbeat intervals) to 24 h, and longer than suspect |
| Runtime grace | `runtime_grace_seconds` | 300 s past `max_runtime_seconds` | 60 s to 24 h |
| Queued jobs per submitter | `queued_limit` | 20 | 1 to 10 000 |
| Live attempts per submitter | `live_attempt_limit` | 2 | 1 to 1 000 |
| Waiting claims per node | `waiting_claims_per_node` | 1 | 1 to 16 |
| Unstarted offers per node | `unstarted_offers_per_node` | 4 | 1 to 64 |
| Lapsed offers before exclusion | `abandoned_offers_before_exclusion` | 3 | 1 to 100 |

### Applying a tuning

A tuning replaces the whole current tuning: a setting it leaves out takes its default. The coordinator checks it in this order, and refuses it at the first failure without changing anything:

1. The checks every signed request gets ([What the coordinator checks](#what-the-coordinator-checks)): the object, an operator device as signer (`wrong_identity_kind`), the body (`unknown_field`, `non_integer_number`, a `previous_hash` that is not 32 bytes as `invalid_body`).
2. The roster, as for every request ([What the coordinator checks](#what-the-coordinator-checks), step 4): if a new roster arrived after step 1, the tuning is refused as `roster_changed` (409) and is not recorded. The policy in force is recomputed for the roster held first, so policy events for the new roster may be logged. Send the same object again and it is checked under the new roster.
3. The grant: `schedule.tuning.write`, with the signer's own presence signature.
4. A repeat: the current tuning sent again, including a copy sent at the same time as the first, is answered with the policy (HTTP 200); any other object already seen is `replayed` (409). A repeat is authorized again in step 3, so it needs the grant when it is sent.
5. The chain: `previous_hash` must be the content hash of the current tuning, and absent when there is none (`tuning_chain_broken`, 409). An older tuning withheld and sent later therefore cannot undo a newer one, and two tunings of the same parent cannot both apply.
6. Each value it sets, in the order of the table except that retry back-off comes last (offer timeout first, then each setting down to lapsed offers before exclusion, then retry back-off): the roster must bound the setting (`setting_not_tunable`, 400), and the value must lie within those bounds and within the safety range (`tuning_out_of_bounds`, 400). Both name the setting in the detail. Retry back-off may have at most the bound's `max_steps` steps, each within the bounds. Values are refused, never clamped.
7. If it sets either liveness threshold, lost must stay later than suspect once the policy below is computed (`invalid_tuning`, 400).

The coordinator then records the object against replay, appends it to the tunings and logs a `tuning_applied` policy event, in one transaction. The response is the policy with the tuning applied.

### The policy in force

The value in force for each setting is a function of three inputs: the defaults, the roster's bounds and the current tuning. Another implementation computes the same values from [`spec/vectors/scheduling-policy.json`](../../spec/vectors/scheduling-policy.json).

- A setting the roster does not bound is at its default; any tuned value for it is ignored.
- Any other is the tuned value, or its default when the tuning leaves it out, clamped into its bounds and then into the safety range. A default outside the bounds is clamped into them.
- Retry back-off steps are clamped one by one, then cut to the bound's `max_steps`.
- If lost is then not later than suspect and the roster bounds both, suspect keeps its value and lost becomes one second later; if lost's bound and safety range do not reach that far, lost takes the highest value they allow and suspect one second less. The roster refuses bounds in which lost can never be later than suspect, so this always gives a valid pair. It lies within the bounds when each bound overlaps its safety range; where one does not, the safety range wins, as for every setting.
- If lost is not later than suspect and the roster bounds only one of the two, both take their defaults clamped into their bounds; if that pair fails too, both take the engine defaults, and the coordinator raises an alert.

The coordinator recomputes the policy when it first sees a roster it has not computed it under (at the next request or sweep, and after each restart) and when a tuning is applied. A new roster never discards the tuning, which stays the head of the chain: each value is clamped into the new bounds, and a setting the roster no longer bounds goes back to its default.

Every policy event records the values in force after it and the roster's bounds they were computed under, so the last event always holds the bounds of the last recompute. Because the tuning is the same before and after a recompute (applying a tuning logs its own event), only the defaults or the bounds can have moved a setting. The coordinator tells them apart by also computing the policy under the new defaults and the last event's bounds.

A recompute logs `baseline` for the first policy on a database, with nothing before it to compare with, and `bounds_recorded` when the roster's bounds differ from the last event's but no setting moved; neither names a setting or raises an alert. Otherwise it logs each setting that moved, with its old and new values and the roster version, and raises an alert, which the coordinator logs. The reason is the first row that applies:

| Reason | When |
|---|---|
| `engine_default_changed` | The setting's new value is what the new defaults give under the last event's bounds: a newer engine changed the default and the bounds did not move it. |
| `tuning_pinned_by_roster` | The last event's bounds bounded the setting and the new roster does not: it is back at its default. |
| `bounds_widened` | The new value is nearer the tuned value (or the default, when the tuning leaves the setting out) than the value under the last event's bounds. For the retry back-off, nearer means fewer steps' difference in length, then a smaller sum of differences between steps. |
| `bounds_clamped` | Any other move: the new bounds pulled the setting away from its tuned value or default, including a liveness threshold moved to keep lost after suspect. |

A changed value applies from the next decision; nothing already decided is revisited. An offer keeps the expiry it was given, and a claim already waiting keeps its wait. Time-based checks use the values in force at each sweep, so lowering the runtime grace can take back an attempt at the next sweep, and the sweep interval applies from the next wait. A claim is checked against the claim wait in force when it arrives; heartbeat replies carry that limit as `maximum_claim_wait_seconds`, so a worker can follow a change before its next claim.

Fixed values:

| Setting | Value |
|---|---|
| Heartbeat interval (workers) | 15 s; the liveness ranges are set from it |
| Attempts listed per heartbeat | at most 256 |
| Development-key acceptance log | kept 14 days |
| `Retry-After` on HTTP 503 | 5 s |
| Store busy timeout | 5 s |
| Rosters per heartbeat reply | within 1 MiB of signed bytes, at least one |
| `PUT /roster`, `PUT /roster/checkpoint` body | at most 1 MiB, 64 KiB |
| `PUT /relay/admission` body | at most 1 MiB and 64 KiB |

A claim held open waiting for work is not idle: the control API's idle bound, `connection_idle_seconds`, does not apply to it ([operations.md](../operations.md#connection-limits)).

## Prekeys

Each node publishes its current [prekey](sealed-box.md#prekeys) with `PUT /prekeys` (`publishPrekey`): one signed `prekey`, exact bytes, at most 64 KiB (413 beyond). The authority is the object's own signature, not a grant (`prekey-signers` in the [registry](../permissions.md#x-cerebryte-authz)): one identity signature by an active `node` identity of the current roster, and no presence signature. The checks are those of [sealed-box.md](sealed-box.md#prekeys), with the prekey recorded against replay like any request.

| Answer | When |
|---|---|
| 200 | The node's id, the id of the prekey now held for it and that prekey's expiry. The same prekey sent again is answered the same way. A prekey older than the one held is accepted, but the newer is kept and named |
| 400 | The body reasons, `invalid_public_key`; `not_yet_valid`, `expired`, `lifetime_too_long` |
| 401 | `invalid_signature`, `unknown_signer`, `development_signer_not_accepted` |
| 403 | `wrong_identity_kind`, `signers_not_authorized`, `wrong_fleet`, `wrong_audience`, `stale_epoch`, `signer_not_active`, `signer_expired` |
| 409 | `replayed` (other content under the same unique id); `roster_changed`, which the node sends again |
| 413 | `body_too_large` |

The coordinator keeps the newest valid prekey of each node (issued later; on a tie, expiring later, then the greater id, then the greater bytes) and drops it:

- once it expires, beyond the 120 s tolerance (`expired`);
- when a roster raises the epoch above the prekey's (`epoch_raised`);
- when its node stops being an active `node` of the roster (`node_not_active`).

Each drop is logged as `prekey_dropped` with its reason. The coordinator checks every sweep, and whenever it adopts a roster. Each heartbeat reply names the prekey held (`prekey_id`), so a node that sees another id, or none, publishes its own again. That includes a coordinator restored from a snapshot, or one whose database was replaced.

An alive node holding `node.jobs.run` with no valid prekey for two heartbeat intervals by default (`serve --node-without-prekey-after-seconds`, 30 to 3,600 seconds) raises `node_without_prekey`, once until it holds one again: no job can be sealed to it.

## The directory

A submitter reads the rosters and every node's prekey with `POST /directory` (`readDirectory`): one signed `directory-request`, by any active identity holding `roster.read`, audience `coordinator`, at most 120 s, body `{}`. It is recorded against replay. The answer carries:

| Field | Content |
|---|---|
| `rosters` | Every stored roster above the request header's roster version, oldest first, within the heartbeat's 1 MiB budget ([Rosters](#rosters)) |
| `roster_version` | The coordinator's current version |
| `roster_checkpoint` | The newest checkpoint for the current roster, when one is held |
| `prekeys` | The newest valid prekey of every active node, exact signed bytes, in ascending byte order of node id. A node without one is absent |

A request refused after its signature verified carries the three roster fields in its problem body, as a refused heartbeat does, but only when the coordinator's current roster lists its signer as active and unexpired and holding `roster.read`, whatever the request was refused for. One refused for its grants carries none, nor does a suspended, revoked or expired signer's, under any epoch: reading the rosters is what `roster.read` allows. An identity with no roster signs under version 0, catches up from what the refusal carries, and asks again: a node that has just enrolled reads the rosters it lacks this way, signed by its new key ([worker.md](worker.md#enrollment)). Refusals are logged as `directory_request_refused`, but for `rate_limited` and `verification_busy`, which are logged at most once a minute ([operations.md](../operations.md#rate-limits)).

The coordinator adds no authority. A submitter verifies each roster from its own, and checks each prekey against its verified roster before it seals to it ([sealed-box.md](sealed-box.md#prekeys)). It bounds what it reads first, since the reply comes from a party it does not trust: each prekey at most 64 KiB (`prekey_too_large`), copies by content hash or by unique id dropped, and at most two prekeys per node checked (`too_many_prekeys`), each of which costs a signature check and a trial encapsulation.

## Recipients

At submit, the coordinator reads the payload's [box](sealed-box.md#layout) header and nothing else: it holds no key that opens it. A payload that is not a box, because it does not begin with the box version 1, is refused as `payload_not_sealed`; one whose header does not parse as `invalid_sealed_payload`, or `unknown_suite` for a suite this engine does not implement. Each is HTTP 400, logged as `submission_refused`, and records nothing. The recipients, each a node id and the id of the prekey it was sealed to, are kept with the job and never changed.

[Placement](#placement) offers the job only to a recipient. A recipient the roster does not list, or does not let run the job, is never offered it, and the worker's own check stays the authority ([worker.md](worker.md#verifying-a-job-spec)).

A job none of whose recipients could be offered it (each is inactive, not in the roster, without the grant or the labels, too small for the job by its roster caps, or excluded from the job) is still accepted, since a roster can change. It waits until its spec expires, as an excluded job does. The coordinator checks at submit and every sweep, counts such jobs (`queue_jobs_without_recipient`) and raises `job_without_recipient` once per job.

## Storage

The queue lives in `coordinator.sqlite` in the coordinator's state directory, with the replay records of every accepted object, so a restarted coordinator still refuses replays. Restoring a snapshot keeps them: the restore carries every replay record of the database it replaces, and holds each of its jobs' (submitter, unique id) until the spec's expiry plus 120 s, so no object accepted since the snapshot can be accepted again. A restore also takes the tuning back to the snapshot's: a tuning applied since stays spent, and the next must chain on the snapshot's tuning. A restore never takes the roster back: rosters newer than the snapshot's, and a newer checkpoint, are re-verified and carried into the restored database. The roster chain is append-only and kept for the life of the database; only the newest checkpoint is kept, and only the newest relay admission record of the current roster, which a restore takes back to the snapshot's. Each job's recipients are kept with it and never changed; the newest prekey of each node is kept until it is dropped ([Prekeys](#prekeys)), so the directory survives a restart. More logs sit beside the append-only job histories: node events (fences of other nodes' attempts and `started_without_acknowledgment` violations); every tuning applied, as its exact signed bytes, and every policy event, each with the values in force after it and the bounds they were computed under; all three append-only and kept; and acceptances under the development key, kept 14 days ([data-lifecycle.md](../data-lifecycle.md)) and then pruned by the sweep. The database refuses to change, delete or replace an entry of these logs or of the roster chain, except that a development-key acceptance may be deleted once it is 14 days old by the database's own clock, which the pruning also reads. Jobs are kept; nothing prunes them yet. The tables that guard only some of their updates (jobs, attempts, job recipients and enrollment requests) refuse a replace on each key too, and an update that gives a row a key another row holds ([data-lifecycle.md](../data-lifecycle.md)). The schema is applied by numbered migrations, recorded with checksums; before applying any to an existing database, the coordinator takes a snapshot. Operating the state directory is described in [operations.md](../operations.md#coordinator-state).
