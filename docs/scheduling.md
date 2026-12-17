# Scheduling

Status: partly implemented. M0 has one queue with bands, placement by fit, per-identity limits and the fencing rules; the queue's exact behaviour is specified in [the job queue](spec/job-queue.md). Promotion after wait targets, reserves, pre-emption, reservations and deploys are M1 or later. Until job classes carry their bands, `urgent` is refused for every submitter.

## Bands

One queue with five fixed priority bands.

| Band | Notes |
|---|---|
| `urgent` | Deploys. |
| `interactive` | |
| `ci` | |
| `batch` | Default. |
| `background` | Pre-emptible by consent. |

Operators assign job classes to bands at the vault console. Jobs may lower their own band. A waiting job is promoted one band, once, after a per-band wait target; never into `urgent`. A job waiting twice its band's target raises an alert.

| Band | Wait target |
|---|---|
| `interactive` | 2 minutes |
| `ci` | 10 minutes |
| `batch` | 4 hours |
| `background` | 24 hours |

Agents may submit only to `batch` and `background`.

Within a band, jobs run in submission order. The order uses integers only and nothing random ([job queue](spec/job-queue.md#placement)).

## Per-identity limits

Every submitter except an operator device may have at most 20 jobs queued and 2 offered or running at once, by default. The operator has no limit.

## Limits on what a node holds

So that one node cannot hoard work it does not run (the numbers are defaults):

- a node has one waiting claim; a newer claim replaces the older one;
- a node holds at most 4 offers it has not started;
- a node that lets 3 offers of the same job lapse is never offered that job again;
- a running attempt is taken back once it runs past its job's `max_runtime_seconds` plus a grace period (300 s), as an infrastructure failure, so a node cannot hold started work it never finishes ([job queue](spec/job-queue.md#runtime-deadline)).

The coordinator places work on a node only where the node's own roster grant (`node.jobs.run`) allows that job class on that node's labels, and never beyond the node's capacity caps in the roster: per resource, the lower of what the node reports and its cap. Every node must have memory and CPU caps in the roster, so caps are set at enrollment ([job queue](spec/job-queue.md#placement)).

## Tunable values

The queue's numbers are tunable: the per-identity limits and the node limits above, the runtime grace, the node liveness thresholds, the retry back-off, the offer timeout, the longest claim wait and the sweep interval. The engine enforces a hard safety range on each value.

- **Bounds** are set at the vault console, in the roster ([roster](spec/roster.md#scheduling-bounds)). A setting without bounds is not tunable and stays at its default.
- **Tuning** within the bounds is done from a workstation: an operator device signs a `scheduling-tuning` with its identity key and, with Touch ID, its presence key ([job objects](spec/job-spec.md#scheduling-tuning)), under the permission `schedule.tuning.write`. Each tuning names the one it replaces, so an older one sent late cannot undo a newer one.
- **Values out of range are refused**, never clamped, when a tuning is applied.
- **A new roster that changes the bounds** keeps the tuning and clamps each value into the new bounds: narrower bounds pull values in, wider bounds let them move back toward the tuned value, and removing a setting's bounds puts it back to its default. A new engine whose defaults differ moves values too. Each moved value is logged with its cause and raises an alert.

```mermaid
%%{init: {"sequence": {"diagramMarginX": 160}}}%%
sequenceDiagram
  participant W as Workstation
  participant C as Coordinator
  participant V as Vault console
  V->>C: roster with<br/>scheduling bounds
  W->>C: GET /scheduling/tuning
  C-->>W: bounds, current tuning,<br/>values in force
  Note over W: Touch ID
  W->>C: PUT /scheduling/tuning<br/>(previous_hash = current)
  C->>C: roster unchanged since<br/>the object was checked
  C->>C: grant, chain,<br/>bounds and safety ranges
  C-->>W: values in force
  V->>C: roster with<br/>new bounds
  C->>C: clamp, log each change<br/>with its cause, alert
```

The checks, the computation of the values in force, when a change takes effect and the defaults and safety ranges are in [the job queue](spec/job-queue.md#tunable-values).

## Reserves

Reserves, not kills. Each node keeps:

- a system and control-plane reserve,
- a small urgent reserve for deploys,
- a floor that model services cannot take.

Until reserves are set at the vault console (M1), a worker keeps back a system reserve computed from its physical memory, and reports the rest as its allocatable memory ([worker.md](spec/worker.md#capacity)). The reserve is the larger of 4 GiB and the sum of:

| Physical memory band | Reserved |
|---|---|
| the first 4 GiB | 25% |
| the next 4 GiB (4 to 8 GiB) | 20% |
| the next 8 GiB (8 to 16 GiB) | 10% |
| 16 to 128 GiB | 6% |
| above 128 GiB | 2% |

Each band's share is rounded down to whole bytes. The 4 GiB floor decides up to about 39 GiB of physical memory. For example:

| Physical memory | Reserve | Allocatable |
|---|---|---|
| 16 GiB | 4 GiB | 12 GiB |
| 64 GiB | 5 884 105 195 bytes (about 5.48 GiB) | about 58.52 GiB |
| 128 GiB | 10 007 273 799 bytes (about 9.32 GiB) | about 118.68 GiB |
| 512 GiB | 18 253 611 007 bytes (about 17 GiB) | about 495 GiB |

`cerebryte-worker run --system-reserve-bytes` replaces the computed reserve; a worker whose reserve is not below its physical memory refuses to start. The urgent reserve and the model-service floor do not exist yet. Console-set reserves will replace all of this in M1.

## Pre-emption rules

A worker stops a running job only on:

1. a Touch ID-signed order,
2. the job's own opt-in, or
3. the cancel, suspension, fencing and max-runtime rules.

The coordinator can never stop work on its own word. Jobs with side effects and GitHub runner jobs are never pre-empted. Pre-emptions are counted separately from failure retries, with a budget of 3 per job.

## Resource model and detection

- Memory is the currency and is never overcommitted.
- Jobs declare memory, CPU and counted resources (GPU, macOS VM slots).
- Workers detect their own capacity (memory, CPU, GPU, disk) and report it in signed heartbeats.
- Linux VMs get no Metal, so model inference is always a native-host lease.
- At most 2 concurrent macOS VMs per Mac.

## Max runtime

Every job class has a mandatory maximum runtime, enforced by the worker; every job spec carries one ([job objects](spec/job-spec.md#job-spec)). CI jobs have a maximum of 2 hours.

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

- The urgent reserve's and the model-service floor's default sizes are not specified.
