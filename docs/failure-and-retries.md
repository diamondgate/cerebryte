# Failure and retries

Status: designed, not yet implemented.

## Heartbeats and node states

Workers send signed heartbeats every 15 s. They also feed clock-offset checks.

| State | Trigger | Effect |
|---|---|---|
| suspect | 1 min of silence | Nothing is rescheduled. |
| lost | 3 min of silence | Attempts on the node are treated as infrastructure failures. |

Thresholds are configurable per fleet and per job class.

## Attempt fencing

Every attempt has a number. A reconnecting worker reports what it is running. If its attempt is stale it must stop the job, and its results and logs are refused.

Secret leases are bound to the attempt. A new attempt gets a new lease, the old lease is revoked, and tokens minted from it are revoked at the provider.

## Retry-safety classes

Declared per job class in the job spec.

| Class | Examples | After an infrastructure failure |
|---|---|---|
| idempotent (default) | builds, tests, read-only analysis | Retried automatically on another node, up to 2 times, with back-off. |
| side effects | deploys, production writes, exports to external systems | Never retried automatically. |
| checkpointed | long MLX runs, large data jobs | Resumes from the last checkpoint. |

## Outcome unknown

A side-effects job that hits an infrastructure failure is marked outcome unknown. The operator is alerted to retry, mark done, or investigate.

## Infrastructure failures versus job failures

Node lost, VM crash and pre-emption are infrastructure failures and follow the rules above. A job's own non-zero exit is not retried unless its class opts in (for example, retrying a flaky test suite once). Retries are capped and counted.

## Pre-emption counting

Pre-emptions are counted separately from failure retries. See [scheduling.md](scheduling.md) for what may pre-empt.

## Special cases

- GitHub JIT runners: not rescued. Re-running belongs to GitHub; Cerebryte reports and cleans up.
- Gang jobs: losing one member stops and dissolves the whole cluster. It is retried as a whole only if idempotent or checkpointed.
- Services: restarted on another node with enough capacity, if one exists.
- Coordinator down: workers finish current jobs and buffer results and signed log heads on local disk within a limit, then deliver them when the coordinator returns. Logs themselves always stay on the worker that ran the job and are served from there. No new work starts. On restart the coordinator rebuilds state from SQLite and reconciles with worker reports.
- Power: nodes are always on by default. Wake-on-demand is a possible later option, not built.

## Metrics and alerts

Metrics: suspect and lost nodes, retries by cause, duplicate runs prevented, jobs in outcome unknown, time waiting for the vault.

Alerts: a lost node, any outcome-unknown job, frequent retries in a class.

## Open questions

- The local buffer limit for a coordinator outage is not specified.
- Back-off parameters are not specified.
