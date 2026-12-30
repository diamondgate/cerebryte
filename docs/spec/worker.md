# Worker

Status: implemented. The checks on this page are in `CerebryteJobs` (`WorkerVerifier`), tested on macOS and Linux. The worker agent that runs them, `cerebryte-worker` (`CerebryteWorker`), is macOS only and runs one task, the built-in `cerebryte.diagnostic` ([job-spec.md](job-spec.md#payload)); containers, macOS VMs and leases are later work. A worker joins its fleet by enrollment alone ([Enrollment](#enrollment)), and counts what it does in metrics of its own ([Metrics reports](#metrics-reports)). How to run one is in [Getting started](../getting-started.md#run-a-worker); its state directory, logs, alerts and settings are in [Operations](../operations.md#worker-state).

The coordinator holds no authority ([architecture.md](../architecture.md)). It passes job specs and cancels on to the worker as the exact signed bytes it received. The worker that acts on them verifies those bytes itself, against its own verified roster, before it runs anything or stops anything. Nothing the coordinator says is taken on trust: a hostile or mistaken coordinator can offer the worker anything, and the checks below decide.

A worker checks against:

- its current verified roster ([roster.md](roster.md)) and the highest roster epoch it has accepted, raised only from rosters;
- its own roster id, which names its labels and its `node.jobs.run` grant;
- its clock, in whole seconds;
- its replay store ([signed-object.md](signed-object.md#identity-replay-and-hashing));
- for a job spec, its own record of the job: the highest attempt of it this worker recorded, and whether an earlier attempt of it began executing here, or has not ended and still may.

## Enrollment

A worker joins a fleet only by enrollment ([enrollment.md](enrollment.md)): the authority issues a single-use token, the worker sends a request through the coordinator, and once the operator has compared the words on both sides the authority answers with the roster that lists the node. `cerebryte-worker run` on a state directory with neither a pinned node id nor `fleet-trust.json` enrolls before it starts. A directory holding only one of the two never enrolls: it is refused at start, with `identity` (`not_enrolled`) or `trust`.

Until it has a bundle, the worker logs `awaiting_enrollment` once and looks for one every 2 s. `cerebryte-worker enroll` hands it over: it writes the bundle, the node id the token grants, how the key is held and how the request was confirmed into `enrollment-bundle.json` (mode 0600), refusing a directory that is enrolled or already enrolling. It then waits, by default up to 120 s (`--wait-seconds`), until the coordinator holds the request, and prints the fingerprint's 12 words in four groups. It computes them from the request the worker kept, which holds public keys only; no word is written or logged anywhere. The operator compares the first six with the authority's and types the last six there.

Two choices are explicit and recorded in the request, never inferred from the environment. The node key is made in this Mac's Secure Enclave unless `--software-key` is given. The confirmation is `remote` unless `--confirmed-at-console` is given. Either a software key or a remote confirmation puts the request under the ceiling ([enrollment.md](enrollment.md#ceiling)).

The worker takes these steps. Each writes its result before the next begins, so a restart resumes at the newest result:

| Step | What the worker does | What it keeps |
|---|---|---|
| Take up | Logs `enrollment_started` (`node_id`, `key_storage`, `confirmation`). Reads the authority's key and newest prekey (`GET /enrollment/authority`) and checks both against the bundle ([enrollment.md](enrollment.md#authority-key)). It measures its clock against the coordinator's from the same read, logging `enrollment_clock_offset`, and ends the enrollment, having sent nothing, when the two are certainly further apart than its `clock_offset_refuse_milliseconds` ([time.md](time.md#enrollment)). While the authority has published none, or the coordinator fails, it waits | `enrollment-taken-up.json`: when, the first time |
| Prepare | Makes the node key and a reply key, then signs the request and seals it to the authority | `node-key` or `node-hardware-key`, `enrollment-reply-key`, `enrollment-request.json`; the bundle is removed |
| Send | `POST /enrollment/requests` until the coordinator holds it, then logs `enrollment_fingerprint_ready` (`request_id`) | `enrollment-sent.json` |
| Wait | `GET /enrollment/requests/{requestId}/response` every 2 s | |
| Adopt | Opens the response with the reply key ([enrollment.md](enrollment.md#response)). It reads the rosters it lacks with directory requests signed by the new key; the coordinator answers the first, under no roster yet, as `stale_epoch` with the chain attached. It verifies the whole chain from the response's trust in memory and checks that the newest roster lists the node under exactly its keys, kind and protection ([enrollment.md](enrollment.md#adoption)) | `enrollment-adopted.json` |
| Finish | Checks that the node key is the one the newest roster lists for the node. In one transaction: stores the chain, pins the node id with its key, and records the event `enrollment_completed`. It then logs `roster_adopted` (`source` `enrollment`) for each roster and `enrollment_completed` (`node_id`, `request_id`, `roster_version`, and `relay`: the node's relay marks in the newest roster, comma-separated, or `none`, since the bundle carries none), writes `fleet-trust.json`, and removes the enrollment files. The worker then starts as usual | `worker.sqlite`, `fleet-trust.json` |

The first heartbeat brings the roster's checkpoint, so a worker that has just enrolled may raise `roster_stale` with no age once at start.

A restart at any step uses the same keys again. A request sent again is the same bytes, which the coordinator answers as before. An adoption kept but not finished is finished at the next start, before anything else. The worker gives up 840 s, the token's 600 s and twice the 120 s clock tolerance, after it first took up the bundle, across restarts, while it has not made the request or the coordinator has not taken it. Once the request is sent, it gives up 840 s after that when the coordinator answers that no response has come. While the coordinator cannot be reached it keeps waiting, however long, since a response the authority stored meanwhile would still be there; once the coordinator answers, the request it no longer holds ends the enrollment as `request_not_held`.

Any other refusal ends the enrollment. The worker removes every enrollment file, and the node key unless a node id is pinned, and logs `enrollment_failed` at error with `reason` and `request_id` (or `none`). The directory is then as before, waiting for a new bundle. The reasons are:

- the bundle's own, such as `invalid_bundle`, and the authority checks', such as `authority_key_mismatch` for a bundle whose key hash names another key;
- the coordinator's refusals, such as `token_not_open` for a token never announced, or `token_used`;
- `request_not_held`: the coordinator no longer holds the request, because it was denied, refused or has expired;
- `enrollment_expired`, past the window above;
- `clock_offset_exceeded`: the coordinator's clock is certainly further from the worker's than its refuse limit ([time.md](time.md#enrollment)). Nothing was sent, so the token is not used;
- `adoption_too_large`: the rosters to adopt are larger than `enrollment-adopted.json` may be, 256 MiB, about 192 rosters at their largest;
- `hardware_key_unavailable`: this Mac has no Secure Enclave, or one that cannot make the key;
- `node_key_not_pinned`: a node key file is in the directory before the bundle is taken up, with no id pinned. The enrollment did not make it, so it neither uses nor removes it: the key stays for the operator;
- `key_storage_conflict`: a software key was asked for, and a Secure Enclave key file is in the directory;
- `enrollment_state_malformed`: an enrollment file that does not parse, or a reply key file that is not one by its tag or length;
- `invalid_answer`: an answer the API does not define;
- `node_route_held`: the roster binds the node to a role holding `node.route`, which only the coordinator's own identity holds ([enrollment.md](enrollment.md#the-coordinator));
- the response's refusal reasons ([enrollment.md](enrollment.md#adoption)), which also raise the alert `enrollment_response_refused` (`request_id`, `reason`);
- `engine_too_old`: the response's roster, or a roster of the chain, needs a newer engine than the worker's. `enrollment_failed` carries a `detail` naming both versions, and no alert is raised. Upgrade the engine, then hand over a new bundle.

A file the worker cannot read or write, for its permissions, its owner or the file system, ends nothing: the worker stops, naming it, and keeps every file, so it resumes once started again. So does a Secure Enclave key it made but could not write, after which it may ask the Secure Enclave again. Once the node id is pinned the enrollment cannot end at all, so a damaged `enrollment-adopted.json` stops the worker too, and the file is kept for the operator.

### Hardware keys

A node key in the Secure Enclave is two private keys, ML-DSA-65 and P-256, that never leave it. `node-hardware-key` (mode 0600) holds blobs that only this Mac's Secure Enclave can use, and the public key. The roster records both halves as `hardware`. The worker service creates the key itself while it enrolls, and `enroll` never does, so the key file is the service's own from the start. No access condition is set, so signing needs no one present, once the Mac has been unlocked after boot, and the blobs do not keep the key from the worker's own user: any process running as that user that can read `node-hardware-key` can sign with it, whatever binary it runs and whether a user LaunchAgent or a login session started it. A system LaunchDaemon is untested ([#357](https://github.com/diamondgate/cerebryte/issues/357)). What they keep it from is a copy of the file taken off this Mac, in a backup or on a disk taken out, since the keys never leave this Mac's Secure Enclave; the file's owner-only mode keeps it from other users, though not from root, who can read any file. Whether root can sign with it is untested too.

The Secure Enclave framework has two behaviors that shape this code:

- Given a damaged key blob, it stops the process rather than reporting an error. So the worker checks the whole file before any blob reaches it: the type tag, the lengths, a SHA-256 digest of the contents, and that the key it gets back has the public key recorded with it.
- Asked for an ML-DSA key on a Secure Enclave that has none, it may stop the process. So the worker writes `enrollment-hardware-key-attempt` before asking. A start that finds that marker without a key does not ask again, and ends the enrollment as `hardware_key_unavailable`. Enroll again with `--software-key`.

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

While the worker's clock refuses new work ([time.md](time.md#in-the-coordinator-and-the-worker)), it checks no offer at all: it refuses each one with the reason `clock_refused`, logging `offer_refused` with the clock's state as its `detail`, and records nothing else of it. An attempt it admitted but has not asked to start is refused then too, the same way. The coordinator offers the job again at once, and excludes the node from the job only after several `clock_refused` for it ([Refusing](#refusing)).

### Refusing

A refusal is an `attempt-result` with outcome `refused` and the refusal reason as its `reason` ([job-spec.md](job-spec.md#attempt-result)). The coordinator ends the attempt, requeues the job, counts no retry, and never offers the job to this node again ([job-queue.md](job-queue.md#offer-then-start)), except for `clock_refused`, which says only that the worker's clock refused new work: the node may be offered the job again once it claims, until it has refused it so `clock_refusals_exclusion_threshold` times ([job-queue.md](job-queue.md#offer-then-start)).

Reasons: `offer_mismatch`, `stale_offer`, every signed-object reason, `wrong_identity_kind`, every body reason, `invalid_body`, `band_not_allowed`, the sealing reasons ([Opening the payload](#opening-the-payload)), `invalid_payload`, every grant denial reason, `labels_not_matched`, `unsupported_task`, `leases_unavailable`, `insufficient_capacity`, `roster_stale_for_work`.

A refusal is queued in the worker's outbox in the transaction that records it, so a lost connection does not lose it ([Outages](#outages)).

## Prekeys

A worker publishes a [prekey](sealed-box.md#prekeys) so submitters can seal jobs to it. Once it holds a roster that keeps it in service, it makes a new one when it holds none that is valid, every 24 hours, as soon as it adopts a roster that raises the epoch, and when a heartbeat reply names a prekey it does not hold (for example after its state directory was restored). It signs each with its identity key for 172 800 s, under the epoch and roster version it holds, and logs `prekey_created`. Its current prekey is the newest it holds that was issued no more than 120 s ahead of its clock; one issued further ahead, by a clock that ran ahead, is passed over, and a new one is made. While its clock refuses new work ([time.md](time.md#in-the-coordinator-and-the-worker)) it makes and rotates none: signed at what its clock reads, ahead of the time it judges by while a forward step settles, a new one would not be current yet, and each pass would make another. It makes one once the clock takes work again.

An unknown prekey id is answered with a new prekey at most once every 15 minutes by default (`run --unknown-prekey-replacement-interval-seconds`, 60 to 86,400 seconds), only while the worker holds fewer than eight prekeys, and once per id: the worker remembers the last 64 ids it answered, so an id named again after 64 others is answered again. Each such id is logged as `unknown_prekey_named`. A coordinator naming unknown ids faster, by fault or on purpose, gets the current prekey published again instead, and `prekey_churn` is raised, at most once every 15 minutes by default (`run --prekey-churn-alert-interval-seconds`, 60 to 86,400 seconds).

Each heartbeat reply names the prekey the coordinator holds for the node (`prekey_id`, [job-queue.md](job-queue.md#prekeys)). When that is not the worker's current prekey, the worker publishes it with `PUT /prekeys`, in the background and under its back-off, and logs `prekey_published` once the coordinator names it. It records an event in its database only when that prekey differs from the last one it recorded since it started, so a coordinator that keeps forgetting the prekey cannot grow the event log without bound. A definitive refusal is logged as `prekey_publish_refused` and not sent again under the same roster; `roster_changed` is sent again. A refusal for its time window (`not_yet_valid`, `expired`) is logged the same way and sent again once the coordinator takes a request's time, such as the next heartbeat. It raises `clock_skew_suspected` once, unless a heartbeat or result already has, until a publication is accepted: accepted heartbeats do not end that episode, since it is the prekey's time that is refused.

Private prekeys never go in the database. Each is an owner-only file (mode 0600) in `prekeys/` in the state directory (mode 0700), named by the prekey's id: a type tag, the key's 64-byte integrity-checked representation, then its signed prekey. A file that is damaged, belongs to another node, or is open to others stops the worker from starting, naming the file; one left half written by a crash is removed at start ([Operations](../operations.md#worker-state)).

A prekey is deleted, with its file, once more than 86 640 s have passed since it expired: the longest a job spec may live after it was sealed, plus the clock tolerances. A prekey that an attempt not yet ended was sealed to is kept until that attempt ends, so the attempt can still be opened. Each deletion is logged as `prekey_deleted`, with an event. The quarantine after a [clock reset](time.md#quarantine) deletes every prekey no attempt not yet ended was sealed to at once, expired or not (`cause` `clock_reset`), then makes and publishes a new one; a heartbeat reply still naming a deleted one is answered by that new prekey, not by another.

When the coordinator has held no valid prekey of this node, one the worker holds and inside its validity, for 15 minutes of the worker's uptime by default (`run --prekey-unpublished-after-seconds`, 60 to 86,400 seconds), the worker raises `prekey_unpublished`, once until it is published again, unless the roster takes the node out of service or the coordinator refuses its heartbeats for its standing ([Claiming](#claiming)).

## Verifying a cancel

A cancel reaches a worker only inside a heartbeat reply. The reply carries `stop` with reason `canceled` and the signed cancel, for an attempt the worker listed ([job-queue.md](job-queue.md#fencing)). The worker checks the cancel against the attempt's job, as it recorded the job when it admitted it.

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

A cancel is checked and obeyed at the worker's guarded time even while its clock refuses new work. Only while a forward step settles is a cancel that is not yet valid by the old timeline held rather than refused: the attempt runs on, `stop_not_obeyed` is logged with `clock_unconfirmed` as the reason, and the cancel is checked again when it comes once the step settles ([time.md](time.md#in-the-coordinator-and-the-worker)).

The worker never relaxes a cancel's expiry: an expired cancel is not obeyed. `roster_stale`, `replay_store_unavailable` and `checked_by_another_verifier` refuse nothing here either. The worker recovers as for a job spec (fetch roster, retry store, check again through the verifier for the roster it holds), and the cancel arrives again with the next reply.

## Sessions

The worker reaches the coordinator through two sessions ([session.md](session.md)): its control session, for its heartbeats, starts, results, prekeys and metrics reports, one request at a time in the order they were made, but for heartbeats (below); and its claim session, for its claims alone. A claim waits for work for up to its wait, and a session carries one request at a time, so a claim waiting in its own session holds back nothing else the worker sends. Its enrollment goes outside both, since it comes before the worker holds a roster identity. Every request is signed by itself, and the coordinator checks each on its own signature, whichever session carries it. The coordinator answers none of a worker's signed requests outside a session: it refuses each as `session_required` ([session.md](session.md#use)).

It opens each session when it first needs one, as the command-line client does ([session.md](session.md#the-client)): only with a roster checkpointed within the bound it claims by (check 8's bound for work without secrets), caught up through the signed directory first when it is not, and only to a responder its roster lists as an active node holding `node.route`. The rosters and checkpoints the directory delivers are adopted as from a heartbeat's reply, and counted, logged and raised under source `directory`. Past that bound even then, the worker claims nothing, skipping its claims rather than sending them, a claim waiting to be sent again among them, and opens no new session. Its claim session is never kept past the bound: a claim made just as the roster crossed it is held back, not sent, and the claim session ends as `client_roster_stale`. A control session already open carries on for its heartbeats, starts, results, prekeys and reports, checked against the roster held, until it ends for another reason: the coordinator closes it or no longer holds it, as after a restart or past its maximum age; a frame is refused or the frame limit is reached; no answer comes back; or the roster held changes the epoch or the coordinator's entry, or no longer lists it holding `node.route`. It carries on no longer than the worker's own maximum age for it, 12 hours after its hello by default (`run --stale-roster-session-maximum-age-seconds`, 300 to 43,200 seconds), timed on the worker's monotonic clock: once it is older than that the worker ends it as `client_session_aged` instead of sending its next request, its next heartbeat at the latest, whatever the coordinator's own maximum age, since a coordinator that a newer roster revoked need not keep one. With its roster fresh the worker leaves the session's age to the coordinator. The worker never ends its control session as `client_roster_stale` ([session.md](session.md#the-client)). Once it has ended, every request that needs a session counts as not sent, and none opens until a checkpoint within the bound reaches the worker through the directory, which it asks at most once a heartbeat interval while past the bound, since each read is charged to its request budget; then it opens its sessions and claims as before. It raises `roster_stale` as its roster crosses the bound, and no `coordinator_unreachable` for heartbeats held back so, as long as the directory answers: a heartbeat not sent because the directory read or the handshake got no answer is an outage, with the roster stale or not, and so is any heartbeat of a worker that holds no roster, for which no `roster_stale` is raised ([operations.md](../operations.md#worker-log)). The fleet's checkpoints must keep coming ([permissions.md](../permissions.md#roster-staleness)). It signs each hello and finish by its raw clock, and judges the accept by its guarded clock ([time.md](time.md#two-clocks)).

A heartbeat takes the control session's next turn, ahead of any request already waiting, so it waits behind no more than the exchange in flight. That is one frame, given 30 s without a byte of its answer and 60 s in all, and, when its request had to open the session first, the opening's calls before it, each held to the same limits, and the close of an expiring session before those. That close is sent again up to `session_close_retries` times when no answer comes back, every attempt within one 60 s deadline ([session.md](session.md#ending)), so the close step takes at most 60 s however many retries are set. On its own it can therefore hold a heartbeat as long as the 60 s after which the coordinator stands the node suspect ([job-queue.md](job-queue.md#node-liveness)), never the 180 s after which it is lost; behind an exchange in flight, 120 s at most before the opening's calls begin, still short of lost. A coordinator that stalls the opening's calls as well can hold a heartbeat past either; the heartbeat goes as soon as the exchange ends. A heartbeat is signed only once its turn comes, so the time it reports as sent is when its exchange began, never time spent waiting behind another request. A claim takes no turn of the control session's: its frame, in the claim session, is given the longest claim wait the worker asks for and 35 s more without a byte of its answer, and 120 s in all. The worker measures its clock only from answers that open in the session ([time.md](time.md#what-a-party-on-the-path-can-do)): an answer outside it, or one that does not open, is no answer.

Each session is reopened a little before the maximum age the coordinator's accept states, as the command-line client's is ([session.md](session.md#reopening-before-the-maximum-age)): before a request, a session with less than `session_reopen_margin_seconds` left of it (30 s by default, capped at a tenth of the stated age) is closed, then a new one opened, and the next is counted under `worker_session_reopens_total{reason="expiring"}`. The claim session keeps `claim_wait_maximum_seconds` free beside the margin, so it reopens early enough that a claim's longest wait fits in it; a lead of at least half the stated age is dropped. The claim session is renewed so as well while the worker claims nothing, before each wait of a heartbeat interval in its claim loop, so one left idle while the worker has no room is not refused at its next claim. That renewal runs in the claim loop, not with the heartbeats, so a handshake on the claim session's longer timeouts never holds a heartbeat back, and it never runs while a claim waits for work, so no waiting claim is cut. Its age is timed on the worker's monotonic clock from just after the accept passes its checks, before the coordinator starts its own count at the finish. With its roster past the bound, an expiring control session is still closed, and no new one opens until the roster is fresh again, so heartbeats stop up to one margin before the coordinator would have ended the session. With a coordinator whose accept states no maximum age the worker reopens only after a refusal, as below.

Neither session sends anything again on its own: what to send again is the engine's, as [Outages](#outages) says. A request frame that may have reached the coordinator with no authenticated answer back ends its session and counts as no answer, and the next request for that session opens a new one. That covers a session the coordinator no longer holds (`session_unknown`, as after it restarts or once the session is past its maximum age), a frame refused, a frame that does not open here, a `close`, and a connection that closed. A request whose frame never left, or one no session could be opened for, counts as not sent: nothing of it reached the coordinator. A lost answer to a start, a result or a prekey therefore has the same bytes sent again, which the coordinator carries out once and answers under its rules for an exact repeat ([session.md](session.md#over-the-api)): a start is acknowledged again only while its attempt runs, a result is answered as the first was, and a prekey with the prekey the coordinator holds. A heartbeat's reply that lists the attempt `started` settles a start whose answer was lost as its acknowledgment would: the start is not sent again after that. A lost answer to a claim has the same claim sent again in a new claim session, which the coordinator answers with the offer it made, while that stands; a claim whose connection closed while it waited was withdrawn and given nothing, so its repeat is refused `replayed`, and the worker claims again with a new one. A lost heartbeat or report is signed again, so nothing runs twice. That holds for a copy of a request frame that a party on the path delivers first, too: the coordinator carries out the copy once, and the worker's own frame, refused `counter_out_of_order`, counts as no answer under the same rules.

## Claiming

The worker heartbeats every 15 s, and claims work while it may: its clock takes new work ([time.md](time.md#states)), its own estimate of its clock's offset from the coordinator's has been within its refuse limit since it started ([time.md](time.md#the-worker)), it holds a roster with a current enough checkpoint (check 8's bound for work without secrets), the roster lists it as active under the key it was set up with, and it has memory left for one more job. A claim sent again after a failure is checked again first: the clock, the node's standing and the roster's freshness may have changed during its back-off. It waits for work as long as the coordinator's `maximum_claim_wait_seconds` from its last heartbeat reply allows, clamped into its own claim-wait limits ([Operations](../operations.md#worker-settings)), by default 1 s to 25 s. After an offer it admits, it claims again at once; after one it refuses, or an empty answer that came back well before the wait it asked for, it backs off first, so a coordinator cannot drive it in a loop of signed claims.

Each heartbeat says, in its `clock`, when it was signed to the millisecond, which the coordinator requires, and echoes the times of the last one the coordinator took and answered with its times ([job-spec.md](job-spec.md#heartbeat)). From every answer that carries them, a reply or a refusal, the worker measures its clock against the coordinator's and reports the estimate in its metrics; it starts the estimate again when its guard sees a step, or an exchange shows one ([time.md](time.md#measurement)). By it, the worker opens its start gate, vetoes a forward step it does not agree with, and holds its guarded time to its monotonic pace while it disputes its clock ([time.md](time.md#the-worker)). It logs, raises and exports the standing the coordinator reports in each reply, `clock_standing`, and refuses nothing on it; a reply that reports it `unmeasured`, as after the coordinator starts, has the worker heartbeat again at once, at most once a round, so the coordinator's reading completes from the echo.

A worker with no roster catches up before its first heartbeat, through the directory, as its session needs ([Sessions](#sessions)). It signs its first directory request under epoch 0; the coordinator refuses it as `stale_epoch` and sends the roster chain and its checkpoint with the refusal, and the worker verifies them against `fleet-trust.json`, adopts the newest, and opens its session. From then on it signs under the roster it holds and takes newer rosters, and checkpoints, from heartbeat replies, and from the directory whenever its roster is past the bound or does not list the coordinator's responder ([roster.md](roster.md#persistence-and-catch-up)). The coordinator sends rosters only to a node its current roster lists as active ([job-queue.md](job-queue.md#rosters)): a suspended, revoked or expired node gets the refusal's reason alone. That is `signer_not_active` or `signer_expired`, or `stale_epoch` when the roster that took it out of service also raised the epoch, since the epoch is checked first. The worker cannot verify the coordinator's word, so it takes such a refusal as a hint and acts on nothing it cannot undo. It logs `standing_refused` once, stops claiming, and raises neither `coordinator_unreachable`, since the coordinator answers, nor `prekey_unpublished`, until a heartbeat is accepted. Then it logs `standing_restored` and claims again. Meanwhile it keeps heartbeating, attempts already running go on, and results wait in the outbox to be sent again ([Outages](#outages)). A `stale_epoch` refusal that carries rosters, or one to a worker with no roster yet, is the usual catch-up instead. The worker catches up once a roster reinstates the node.

## Running an attempt

An attempt runs only once the coordinator has told the worker `started`, in answer to its start or to a heartbeat that lists it, and begins only while its spec is fresh: once the worker's clock is past the spec's `expires_at` plus the 120 s tolerance, the worker never begins it, whatever the coordinator says, and reports `refused` with the reason `job_expired`. The coordinator answers `started` for the lost attempt of an `outcome_unknown` job for as long as the job waits ([job-queue.md](job-queue.md#fencing)), so this check, not the coordinator, is what keeps a recovered attempt from starting long after its submitter's expiry. The refusal says the attempt never ran, and ends the job `expired`, or `canceled` with a cancel pending ([job-queue.md](job-queue.md#late-refusal)); a coordinator older than this rule refuses it as `outcome_not_allowed` ([Operations](../operations.md#going-back-to-an-older-engine)). The worker logs `attempt_refused` with the reason. So no job begins after `expires_at` plus 120 s on the worker's clock, and none runs more than `max_runtime_seconds` after it begins. Each step is written to the worker's database before the next begins.

```mermaid
flowchart TD
  offer([offer]) --> checks{checks 0 to 8}
  checks -- pass --> admitted[admitted]
  checks -- fail --> refusing[refusing:<br/>refusal queued]
  admitted --> requested[start_requested:<br/>start sent]
  requested -- 200, or a reply<br/>says started --> told[told_started]
  requested -- refused, withdrawn<br/>or lapsed --> dropped([dropped:<br/>nothing reported])
  requested -- stopped before<br/>it ever started --> refusing
  admitted -- clock refuses<br/>new work --> refusing
  told --> executing[executing]
  told -- spec expired<br/>before it began --> refusing
  executing -- exit, max runtime,<br/>cancel --> finished[finished:<br/>result queued]
  executing -- fencing stop --> fenced([fenced:<br/>nothing reported])
  finished --> reported([reported])
  refusing --> reported
```

| Start answer | What the worker does |
|---|---|
| 200 | `told_started`, then runs it |
| 503, 5xx, 429 `rate_limited`, a transport error or a timeout | Sends the same start again after a back-off while it is valid, then a newly signed one. A heartbeat listing the attempt settles it meanwhile: `started` runs it, `withdrawn` drops it. |
| 409 `roster_changed` | Sends the same bytes again; the answer under the new roster is final |
| any other refusal | `dropped`: it never ran, and nothing is reported |

How a run ends:

| Event | Outcome |
|---|---|
| exit code 0 | `succeeded` |
| any other exit code | `failed`, with the exit code |
| `max_runtime_seconds` reached, measured on the worker's monotonic clock | `failed`, reason `max_runtime_exceeded`; not retried. The limit and the task race, so a task that takes exactly `max_runtime_seconds` may fail on the limit: give the limit headroom over the task's expected run |
| a cancel that verifies ([above](#verifying-a-cancel)) | `canceled` |
| a roster that suspends or revokes the job's submitter | `canceled`, reason `submitter_not_active` |
| a roster that takes the node itself out of service | `infrastructure_failure`, reason `node_not_active`; the worker claims nothing more |
| a heartbeat refused for the node's own standing, with no roster that says so ([Claiming](#claiming)) | none: the run goes on and its result is queued as ever; the worker claims nothing until a heartbeat is accepted |
| the executor failing for a reason that is not the job's | `infrastructure_failure` |

The result is signed and queued in the outbox in the same transaction that marks the attempt `finished`. The worker's database refuses a replace on each key of its attempts and its outbox, and an update that gives a row a key another row holds ([data-lifecycle.md](../data-lifecycle.md)).

### Heartbeat replies

Every heartbeat lists the attempts the worker holds and has not reported. The reply answers each one:

| Reply | What the worker does |
|---|---|
| `started` | An attempt still waiting for its start answer is told started and runs, unless its spec has expired ([above](#running-an-attempt)); one running already carries on. |
| `withdrawn` | It never ran: `dropped`, and nothing is sent. |
| `stop`, reason `canceled` | An attempt never told started is answered `refused`, whether or not its cancel verifies. For one that runs, the cancel is checked as [above](#verifying-a-cancel): one that verifies stops the run, which reports `canceled`; one that does not is logged as `cancel_refused`, and the attempt runs on. |
| `stop`, reason `job_expired` | Obeyed only once the worker's own clock is past the spec's expiry plus 120 s. An attempt that never ran reports `refused`. |
| `stop`, reason `superseded`, `not_assigned_to_node` or `unknown_attempt` | Fencing: the run stops and the attempt is `fenced`. No result is sent, since the coordinator has given the work to another attempt or never had it. |
| an attempt the worker did not list | Ignored, and logged as `unexpected_attempt_reply`. |

Every heartbeat also reports the worker's clock (`clock`, [job-spec.md](job-spec.md#heartbeat)). While the worker is `holding` or `behind` its mark, the coordinator refuses its heartbeats signed before the last it took, `stale_heartbeat`, and counts one toward the node's liveness, so its running attempts are not lost meanwhile, when the heartbeat's mark is at or past the last it took and the heartbeat is above the node's floor, for a worker set back by up to about 240 s ([job-queue.md](job-queue.md#node-liveness) has the limits). Set back further, or ahead past the 120 s tolerance, its heartbeats are refused `expired` or `not_yet_valid`, and the coordinator counts each that a recent frame of the worker's own session carried toward the node's liveness alone, while that session lasts. `behind`, the worker claims nothing until its clock is back. A reply carrying a `clock_reset` is checked and applied as [time.md](time.md#reset) says, and a `stale_heartbeat` refusal carrying one too, after which the worker heartbeats again at once. A reset it refuses is logged once, however often it is relayed.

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
| `told_started` | told started; never began running | runs, but only once a heartbeat reply says it is still this node's with no stop for it, since it may have been stopped or given to another node meanwhile, and only while its spec is fresh: past its expiry plus 120 s it reports `refused`, reason `job_expired`, and never runs |
| `executing` | may have run in part | reports `infrastructure_failure`, reason `worker_restarted`, and never runs it again. The coordinator retries an idempotent job as a new attempt, and marks a `side_effects` job `outcome_unknown`. |
| `told_started` or `executing`, with a cancel obeyed before the restart | stopped already | reports `canceled` |
| `finished` | result not yet answered | delivered from the outbox |

The built-in task runs inside the worker's own process, so nothing it started outlives the worker. A worker whose database cannot be settled refuses to start, naming the error; so does one whose stored roster chain no longer verifies ([Operations](../operations.md#worker-state)).

## Outages

The worker treats no outage as permanent:

- **Retries.** Every request to the coordinator is retried with a back-off from 1 s up to 30 s, with full jitter, for as long as it takes. A `Retry-After` on a 503 is honored, up to the worker's `retry_after_ceiling_seconds`. A transport error, a timeout, a 5xx, a 409 `roster_changed` and a 429 `rate_limited`, the node over its request budget, are retried; other refusals are answers.
- **Signing.** A heartbeat is signed afresh for every send, since a repeat would be refused as `replayed`. A claim, start or result is sent again as the same bytes while it is valid, so a repeat whose first answer was lost gets the same answer, and is signed again once it expires. After a `roster_changed` refusal, the worker applies any rosters the refusal carries and sends the same bytes again.
- **Results.** A result stays in the outbox until the coordinator answers it, then 24 hours more (`answered_result_retention_seconds`). A refusal of the node's own standing (`permission_not_granted`, `signer_not_active`, `signer_expired`, `stale_epoch`) keeps it, to be sent again once the standing or the roster is restored. A refusal for its time window (`expired`, `not_yet_valid`) keeps it too, to be signed again after a back-off that starts at a minute, since clocks out of step are not put right in seconds. A 409 `stale_attempt` or `outcome_not_allowed` means the coordinator has moved on, having either recorded an earlier copy whose answer was lost or ended the attempt: the worker stops sending it and raises `result_delivery_unconfirmed`.
- **Coordinator down.** Running attempts finish and their results wait in the outbox. Nothing new is claimed or started. Once no heartbeat has been accepted, refused for the node's standing ([Claiming](#claiming)), refused `stale_heartbeat` when it was signed while the worker's guard was `holding` or `behind`, or refused for its time, `expired` or `not_yet_valid`, whatever the guard's state, for `coordinator_unreachable_after_seconds` (60 s by default), the worker raises `coordinator_unreachable`, once per outage. The next such answer logs `coordinator_reachable`. A stale refusal of a heartbeat signed while set back is the case the coordinator may count toward the node's liveness ([job-queue.md](job-queue.md#node-liveness)), but the worker counts every one as an answer, including those the coordinator does not credit: a node it already holds lost, a heartbeat at or below its node's floor, one whose mark is below the last heartbeat taken for any reason (such as a crash before the mark was written, or a forward step vetoed earlier), and a credit the coordinator could not record. A refusal for its time is the other such case: only a session carries a heartbeat to the coordinator, which judges no heartbeat's time outside one, so the refusal came in the worker's session, and the coordinator may count it toward the node's liveness when its frame came within 240 s of the one before. The worker counts every one as an answer, including those the coordinator does not credit, as for a frame that came later, a node not permitted to heartbeat, or one already lost. Then the node can be taken for lost with no `coordinator_unreachable` raised. Each episode of refusals for its time raises `clock_skew_suspected` all the same, and while they go on the node hears no stop or cancel, and its claims are refused for their time as well. A worker `behind` still raises `clock_behind` meanwhile; one `holding` is set back by no more than its backwards limit, so its heartbeats are stale for no longer than that. On reconnecting, the heartbeat lists everything not yet reported, and the replies settle each attempt.
- **Metrics.** The worker keeps counting while the coordinator is unreachable, and its scrape listener keeps answering. Reports are not queued: the first that gets through carries the totals ([Metrics reports](#metrics-reports)).

## Metrics reports

The worker keeps its own metric registry, of the catalog's worker families, every series labeled with its node id on its scrape listener and at the coordinator ([metrics.md](metrics.md#worker-reports), [Operations](../operations.md#worker-metrics)). It counts:

| Family | Counted when |
|---|---|
| `worker_offers_total{result,reason}` | an offer is admitted, or refused with the reason; not one offered again (`duplicate_offer`), nor one that lapsed before it was looked at |
| `worker_verification_failures_total{object_type,reason}` | a job spec fails the verifier's checks, or its commit; a relayed cancel is not obeyed |
| `worker_outbox_results`, `worker_outbox_retries_total{reason}` | results waiting, at each tick of the watch that also raises `coordinator_unreachable`; a result sent again, under the reason its last send did not settle (`unreachable`, `roster_stale` when it was held back for a roster past the bound, a retryable refusal, a time-window refusal, or one of the node's standing). The first send after a restart is not a retry |
| `worker_restart_recoveries_total{kind}` | at start, for what the last process left ([Restarts](#restarts)): `dropped_attempt` for an `admitted` one, `interrupted_run` for an `executing` one, `canceled_run` for one whose cancel was obeyed; later, `confirmed_start` when a reply confirms a `told_started` one, which then runs unless its spec has expired, and `delivered_result` when a result waiting at start is answered |
| `worker_attempts_running` | an attempt begins or ends |
| `worker_capacity_memory_bytes`, `worker_capacity_cpu_millis`, `worker_system_reserve_bytes` | at start |
| `worker_coordinator_unanswered_seconds` | at each tick of that watch; 0 once a heartbeat is answered, or refused for the node's standing |
| `worker_memory_pressure_events_total{level}`, `worker_swap_used_bytes` | a memory-pressure event while attempts run; swap read with each heartbeat while they run |
| `worker_requests_resent_total{object_type,reason}` | a request sent again as the same bytes after `roster_changed` |
| `worker_sessions_opened_total{session,result}` | a session with the coordinator opened (`opened`), or not, by why: `refused` (the hello or the finish), `unreachable`, `roster_stale`, `responder_not_routing`, `accept_refused`, or `failed`. `session` is `control` or `claim` ([Sessions](#sessions)) |
| `worker_session_reopens_total{session,reason}` | a session opened after one of the same `session` ended, by why that one ended, as its `session_closed` line logs it ([session.md](session.md#the-client)) |

Every `metrics_report_interval_seconds` (60 s by default) on its own clock, on a task of its own, the worker signs its totals as a `node-metrics` ([job-spec.md](job-spec.md#node-metrics)) under its run id, drawn at random at each start, and the next sequence and sends them with `reportNodeMetrics`. The first goes one interval after start. A report gets no answer, or a refusal worth trying again: the worker waits under its usual back-off and sends a new one, with the totals then. After `roster_changed` it sends the same bytes while they are valid, counted as a resend. Any other refusal ends the round, logged once for each reason until a report is taken, at most 32 reasons and the rest once as `other`, so a coordinator inventing reasons cannot grow what the worker remembers; the next interval brings the next report. A value past 2^53 − 1, which the coordinator would refuse the report for, is left out. A report holds at most 512 samples within the size the coordinator takes: a worker with more series sends the first that fit, in the registry's order, and logs `metrics_report_trimmed` once.
