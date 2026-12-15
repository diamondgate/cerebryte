# Scheduling

Status: designed, not yet implemented.

## Bands

One queue with five fixed priority bands.

| Band | Notes |
|---|---|
| `urgent` | Deploys. |
| `interactive` | |
| `ci` | |
| `batch` | Default. |
| `background` | Pre-emptible by consent. |

Operators assign job classes to bands at the vault console. Jobs may lower their own band. A waiting job is promoted one band, once, after a per-band wait target.

## Reserves

Reserves, not kills. Each node keeps:

- a system and control-plane reserve,
- a small urgent reserve for deploys,
- a floor that model services cannot take.

## Pre-emption rules

A worker stops a running job only on:

1. a Touch ID-signed order,
2. the job's own opt-in, or
3. the cancel, suspension, fencing and max-runtime rules.

The coordinator can never stop work on its own word. Jobs with side effects and GitHub runner jobs are never pre-empted. Pre-emptions are counted separately from failure retries.

## Resource model and detection

- Memory is the currency and is never overcommitted.
- Jobs declare memory, CPU and counted resources (GPU, macOS VM slots).
- Workers detect their own capacity (memory, CPU, GPU, disk) and report it in signed heartbeats.
- Linux VMs get no Metal, so model inference is always a native-host lease.
- At most 2 concurrent macOS VMs per Mac.

## Max runtime

Every job class has a mandatory maximum runtime, enforced by the worker.

## Gang runs and reservations

Gang runs and whole-node model services use one reservation primitive: label-selected members, a drain, a signed barrier, worker-enforced timers and a cool-down. The drain waits, then escalates at a deadline against restartable work only.

```mermaid
stateDiagram-v2
  [*] --> Requested
  Requested --> Reserved: Touch ID-signed request verified by members
  Reserved --> Draining: start time reached
  Draining --> Barrier: members empty, or restartable work stopped at the drain deadline
  Draining --> Dissolved: admission timeout
  Barrier --> Running: every member signed ready
  Barrier --> Dissolving: a signature missing after 2 minutes
  Running --> Dissolving: finished, dissolve order, member lost or max runtime
  Dissolving --> Dissolved
  Dissolved --> [*]
```

Losing one member stops and dissolves the whole cluster. See [failure-and-retries.md](failure-and-retries.md).

Defaults (starting values): drain deadline 30 minutes after draining begins; admission timeout 30 minutes after that; mandatory maximum runtime, 8 hours by default. While reserved, members accept only work that ends before the start time. After dissolving, services are restored and a cool-down lets work queued during the run go first before another gang run starts (the operator can override).

A single-node fleet uses the same state machine with one member.

## Deploys

Deploys jump the queue into the urgent reserve, pre-empt nothing, and expire rather than run late. One deploy per target at a time. Job-spec validity for deploys is 15 minutes.

## Recurring signed schedules

Recurring jobs that need high-tier secrets run from a signed schedule registered at the vault console, with an expiry. The vault instantiates each run.

## Configuration split

| Where | What |
|---|---|
| Vault console | Bounds and trust-related policy. |
| Workstation with Touch ID | Tuning within those bounds. |

## Small fleets

A single-node fleet's only node is a vault node, so it cannot run public-repository CI.

## Open questions

- Per-band wait targets and default reserve sizes are not specified.
- Queue/worker protocol details (long-poll versus SSE, job spec schema).
