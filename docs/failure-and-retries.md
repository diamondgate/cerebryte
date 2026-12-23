# Failure and retries

Status: partly implemented. M0's coordinator implements heartbeats and node states, attempts with fencing, and retries by retry-safety class, as specified in [the job queue](spec/job-queue.md). The worker side is implemented for the built-in diagnostic task: it starts attempts only once told `started`, recovers after a restart and rides out coordinator outages with a durable result outbox ([worker.md](spec/worker.md)). Leases, gang jobs, services and log buffering are later work.

## Heartbeats and node states

Workers send signed heartbeats every 15 s. They also feed clock-offset checks.

| State | Trigger | Effect |
|---|---|---|
| suspect | 1 min of silence | Running attempts are not rescheduled. Offers it has not started are withdrawn, except side-effects offers, which are held. |
| lost | 3 min of silence | Attempts on the node are treated as infrastructure failures. A held side-effects offer leaves its job outcome unknown. |

Thresholds are configurable per fleet and per job class. M0 uses the defaults above for every class.

Silence is measured from no earlier than the coordinator's own start, so nodes are not marked lost because the coordinator was down. A heartbeat older than the last one accepted is refused.

## Attempt fencing

Every attempt has a number. A reconnecting worker reports what it is running. If its attempt is stale it must stop the job, and its results and logs are refused.

A job is offered to one node at a time. The node verifies the job spec, then acknowledges the offer and only then starts the job, or refuses it. A worker runs an attempt only once the coordinator tells it `started`, in answer to its start or to a heartbeat listing the offer; a heartbeat listing an offer asks to start it. A node that refused a job, or let three of its offers lapse, is never offered it again.

An offer not acknowledged within 60 seconds lapses. An idempotent or checkpointed job is requeued at once. A side-effects job is held until the node's next heartbeat signed after the claim that drew the offer, so that a request to start still in flight cannot cause it to run twice: if the heartbeat does not list it, it is requeued; if it does, it is started late and tracked from then on; if the node is lost first, the job is outcome unknown. While it is held, a cancel or the spec's expiry waits for that heartbeat: unlisted, the job is canceled or expired; listed, the node is told to stop, and its `refused` answer (it never ran) ends the job, while any other result, or the runtime deadline, decides it as for a running job. A result for an attempt the node was never told `started` is recorded as a protocol violation ([job queue](spec/job-queue.md#offers-that-lapse)).

The coordinator stops an attempt on its own word only when a newer attempt of the job exists, the job is terminal, or the attempt is another node's. It logs each fence once: in the job's history, or for another node's attempt, on the reporting node ([job queue](spec/job-queue.md#fencing)). A lost attempt whose job was requeued keeps running until a newer attempt supersedes it.

Secret leases are bound to the attempt. A new attempt gets a new lease, the old lease is revoked, and tokens minted from it are revoked at the provider.

## Retry-safety classes

Declared per job class in the job spec.

| Class | Examples | After an infrastructure failure |
|---|---|---|
| idempotent (default) | builds, tests, read-only analysis | Retried automatically on another node, up to 2 times, after a back-off of 30 seconds, then 120 seconds. M0 does not yet avoid the node that failed. |
| side effects | deploys, production writes, exports to external systems | Never retried automatically. |
| checkpointed | long MLX runs, large data jobs | Retried as idempotent; the worker resumes from the last checkpoint. |

## Outcome unknown

A side-effects job that hits an infrastructure failure is marked outcome unknown. The operator is alerted to retry, mark done, or investigate.

Its attempt is never stopped by the coordinator. If the node that ran it comes back and reports `succeeded`, `failed` or `canceled`, that late result resolves the job to the reported outcome, with the reason `late_result`, and the signed result is kept on the attempt. If the node was never told to start the attempt and reports `refused`, the coordinator takes its signed word that the job never ran: the job is canceled or expired if that was pending, and otherwise requeued without counting a retry, never again to that node (`late_refusal`). A node that was told to start it never begins it once the spec has expired, beyond the 120 s clock tolerance: it reports `refused` instead, and the coordinator, which takes that from a node told to start only past the spec's expiry, ends the job canceled if a cancel was pending and expired otherwise (`late_refusal`). So a job never begins later than its spec allows.

## Infrastructure failures versus job failures

Node lost, VM crash and pre-emption are infrastructure failures and follow the rules above. So is an attempt that runs longer than its job's maximum runtime plus a grace period (300 s by default, tunable): it is taken back as `runtime_exceeded`, so a node cannot hold work it does not finish ([job queue](spec/job-queue.md#runtime-deadline)). A job's own non-zero exit is not retried unless its class opts in (for example, retrying a flaky test suite once). Retries are capped and counted.

## Pre-emption counting

Pre-emptions are counted separately from failure retries. See [scheduling.md](scheduling.md) for what may pre-empt.

## Special cases

- GitHub JIT runners: not rescued. Re-running belongs to GitHub; Cerebryte reports and cleans up.
- Gang jobs: losing one member stops and dissolves the whole cluster. It is retried as a whole only if idempotent or checkpointed.
- Services: restarted on another node with enough capacity, if one exists.
- Coordinator down: workers finish current jobs and buffer results and signed log heads on local disk within a limit, then deliver them when the coordinator returns. Logs themselves always stay on the worker that ran the job and are served from there. No new work starts. On restart the coordinator rebuilds state from SQLite and reconciles with worker reports.
- Power: nodes are always on by default. Wake-on-demand is a possible later option, not built.

## Metrics and alerts

Metrics: suspect and lost nodes, retries by cause (including runtime deadlines), duplicate runs prevented, jobs in outcome unknown, time waiting for the vault.

Alerts: a lost node, any outcome-unknown job, frequent retries in a class, any result for an attempt its node was never told `started`.

## Open questions

- The local buffer limit for a coordinator outage is not specified.
