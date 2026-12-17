# Worker

Status: the checks on this page are implemented in `CerebryteJobs` (`WorkerVerifier`) and tested on macOS and Linux. The worker agent that runs them is not built yet (diamondgate/cerebryte#12). That includes claiming, starting, running and reporting attempts, local admission and roster freshness, so no executable calls these checks today.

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
  k -- yes --> b{body, payload and<br/>attempt valid?}
  k -- no --> wk[wrong_identity_kind]
  b -- yes --> n{this node's own<br/>grant and labels?}
  b -- no --> br[body reason, invalid_payload<br/>or stale_offer]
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
| 3 | The body, under the same rules as the coordinator, by the same code ([job-spec.md](job-spec.md#job-spec)). Then the [payload](job-spec.md#payload). Then the worker's own record of the job: the attempt must be above every attempt of it this worker recorded, and a job with `side_effects` retry safety that already began executing here is never taken again, nor while an earlier attempt of it has not ended and still may. | `malformed_body` and the other body reasons, `invalid_body`, `band_not_allowed`; `invalid_payload` with a detail; `stale_offer` |
| 4 | **This node's own entitlement:** its `node.jobs.run` grant, evaluated for the job's class and the node's roster labels, and every label the job requests is one of the node's roster labels. | the evaluator's reason, with the detail `node.jobs.run`; `labels_not_matched` |
| 5 | **The submitter's grant:** `jobs.submit`, evaluated for the signer with the job's class, the labels it requests, the tiers and repos its payload names, and the evidence of its signatures ([grants.md](grants.md)). This holds even though the coordinator queued the job. | the evaluator's reason, for example `out_of_scope`, `presence_required` or `template_required`, with the detail `jobs.submit` |
| 6 | The task is one this engine runs, as its own class: the engine reserves the job-class prefix `cerebryte.`, each built-in task runs only as its own class there, and that class runs nothing else. Then a job that names any tier is refused, since no lease can be issued yet. | `unsupported_task`, with a detail; `leases_unavailable` |

Why this order:

- Structure comes before authority, so junk costs no grant evaluation.
- The node's own entitlement comes before the submitter's: a node never runs work outside its own grant, whatever it is offered.
- `leases_unavailable` comes after `jobs.submit`, so tier ceremonies are enforced and visible even while no job naming a tier can run.

Passing these checks records nothing. The worker checks and records through a verifier for the roster it holds, and builds a new one whenever the roster changes. A spec checked through one verifier is recorded only through that same verifier, and only if neither the spec nor its signer has expired since; a later attempt is confirmed the same way. Otherwise it is checked again under the current roster. The worker agent then checks local admission: the job's resources against what the node can allocate, and its roster against the staleness bounds ([permissions.md](../permissions.md#roster-staleness)). Only when it admits the attempt does it record the spec against replay. That replay record and the attempt are written in one transaction. A crash between the two would otherwise leave the spec recorded with no attempt behind it: a later offer of the same attempt would then be refused as `replayed`, which excludes the node from the job for good.

Every job spec and cancel the worker acts on under a development roster is marked as accepted under the development key ([signed-object.md](signed-object.md#verification)), and the worker logs the mark each time: for later attempts and for a cancel delivered again too.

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

Reasons: `offer_mismatch`, `stale_offer`, every signed-object reason, `wrong_identity_kind`, every body reason, `invalid_body`, `band_not_allowed`, `invalid_payload`, every grant denial reason, `labels_not_matched`, `unsupported_task`, `leases_unavailable`.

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
