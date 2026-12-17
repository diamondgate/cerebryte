# Operations

Status: designed, not yet implemented. Sections marked "to be written" are not yet specified. The goal is a guide a stranger can follow to bootstrap their own fleet, with example configs shipped in this repo.

## Hardware and OS prerequisites

- Apple silicon Macs, 1 to 8 on a LAN.
- macOS 26 or later on every node; iOS 26 or later for hardware-backed keys on iPhones.
- Cluster mode: macOS 26.2 or later and Thunderbolt 5 cabling in a ring, kept alongside normal Ethernet.
- Macs that may hold the deploy tier or be promoted to vault primary need their own Touch ID keyboard, not shared through a KVM.
- At most 2 concurrent macOS VMs per Mac under the macOS licence.
- SQLite 3.37 or later on coordinator nodes: the system library, which macOS includes. A Linux build needs `libsqlite3-dev` ([Getting started](getting-started.md)).
- Build toolchain (only on the Mac you build on, not on every node): Swift 6.2 or later, from Xcode 26 or later (recommended) or the Command Line Tools. The Command Line Tools can build the engine; running its tests with them needs an extra flag, and building the macOS app (from M1) needs full Xcode. Details in [Getting started](getting-started.md).

## Node bootstrap outline

A step-by-step guide from first power-on to enrollment will be part of the public docs. Outline:

1. Install macOS and confirm the version floor. To be written.
2. Verify time sync; bootstrap checks it. To be written.
3. Harden the node (see below). To be written in detail.
4. For cluster mode, enable RDMA over Thunderbolt from macOS Recovery (macOS 26.2+, Apple silicon with Thunderbolt 5): in Recovery open Utilities → Terminal, run `rdma_ctl enable`, reboot, then confirm the interfaces with `ibv_devices`. Turn off Thunderbolt Bridge when Macs are cabled in a loop. Source: [Apple TN3205](https://developer.apple.com/documentation/technotes/tn3205-low-latency-communication-with-rdma-over-thunderbolt).
5. Initialise the vault (vault init, seal/unseal, break-glass export). To be written.
6. Enroll the node: single-use token from the vault console, fingerprint comparison, Touch ID approval (see [protocol.md](protocol.md)).
7. Wire GitHub JIT runners. To be written.

Still to be written: job-class, secret and network matrix template with worked examples.

## Coordinator state

The coordinator keeps its queue, and the replay records of every signed object it accepted, in `coordinator.sqlite` inside the directory given with `--state-dir`. The option is required.

The directory must:

- exist already, and be given as an absolute path with no symbolic links anywhere in it (on macOS, `/tmp` and `/var` are symbolic links: use `/private/tmp` and `/private/var`, or a directory under your home);
- be owned by the user the coordinator runs as, with no group or other permissions (mode 0700);
- hold one coordinator only. The coordinator locks the database exclusively; a second one on the same directory stops with an error (`lockedByAnotherProcess`, or `alreadyOpenInThisProcess` within one process).

The coordinator refuses to start, naming the problem, when any of these fail, when the database is not a coordinator database, or when it fails its integrity check. It also refuses a database written by a newer engine.

Never edit the database directly; every change goes through the API, which logs it in each job's history.

### Tuning the queue

The queue's limits and timings can be tuned within the scheduling bounds in the roster ([job queue](spec/job-queue.md#tunable-values)). To allow tuning, add bounds for the settings you want tunable at the vault console; a setting without bounds stays at its default. Tune from an operator device with `PUT /scheduling/tuning`, signed with its presence key; read the bounds, the current tuning and the values in force with `GET /scheduling/tuning`. Each tuning replaces the whole previous one, so start from the values the read returns.

The coordinator keeps every tuning it applied and a policy event for every change to the values in force, both append-only. When a new roster changes the bounds, the coordinator keeps the tuning, clamps each value into the new bounds and logs a warning for each setting it moves, naming the cause: `bounds_clamped` when narrower bounds pulled it, `bounds_widened` when wider bounds let it move back toward its tuned value or default, and `tuning_pinned_by_roster` for a setting the roster no longer bounds. After an upgrade, a setting moved by a changed engine default is logged as `engine_default_changed`. Each warning carries the setting, the old and new values and the roster version. The first time a coordinator computes the policy on a database, it records the values in force as a `baseline` policy event, without a warning. A new roster whose bounds move nothing is recorded as a `bounds_recorded` policy event, also without a warning. Values stay within the bounds when each bound overlaps its safety range; where one does not, the safety range wins. If the bounds leave the node liveness thresholds without a valid pair, the coordinator moves them: with both bounded, to a valid pair within the bounds (or the safety ranges, where those win), logged like any other moved setting; with only one bounded, to the engine defaults, with a warning of its own. To control both thresholds, bound both.

### Snapshots

Before applying schema migrations to an existing database, the coordinator saves a snapshot in `snapshots/` inside the state directory, named `coordinator-<time>-pre-migration.sqlite`. Snapshots are complete, self-contained database files. Nothing deletes them; remove old ones yourself when you no longer need them.

To go back to a snapshot, stop the coordinator, then:

```sh
cerebryte-coordinator restore-snapshot --state-dir <dir>                      # the newest snapshot
cerebryte-coordinator restore-snapshot --state-dir <dir> --snapshot <name>    # a named one
```

The restore first checks the snapshot is a sound coordinator database, then saves the current database as a new `pre-restore` snapshot, then replaces it. Running the restore again without `--snapshot` therefore undoes it. If the coordinator is still running, the restore stops with an error and changes nothing. A restored coordinator forgets jobs newer than the snapshot, but not that their signed objects were spent: the restore carries every replay record of the database it replaces into the restored one, and holds each of its jobs' signer and unique id until the job spec expires. Holds are added only for jobs whose spec, plus the 120 s clock tolerance, has not yet expired. The restore also forgets every start acknowledged after the snapshot. For an attempt offered before the snapshot and started after it, its node's result is refused and recorded as `started_without_acknowledgement`, which raises a violation alert; for one offered after the snapshot, the result is refused as `not_found`. After a restore, expect such alerts for attempts that were running at the time, and check them against the nodes rather than treating them as misbehaviour. A restore also takes the queue's tuning back to the snapshot's; a tuning applied since stays spent, so read the policy and tune again from it. The values in force return to the snapshot's without a policy event, since the restored database's last event already holds them; a roster or engine default that differs from the snapshot's is compared with that event, and logged, at the coordinator's first recompute. If that step fails, the restore puts the current database back and stops with an error. If putting it back fails too, the restore stops with `restoreNotRolledBack`, which reports both failures and names the `pre-restore` snapshot to restore by hand (`restore-snapshot --snapshot <name>`) before starting the coordinator.

To back up the state directory, stop the coordinator and copy the directory, or copy a snapshot.

### Going back to an older engine

An older coordinator may be unable to read what a newer one wrote, so never go back by swapping the binary alone. From the release that added grant evaluation, an attempt refused at start for its node's grants or capacity ends with the reason `start_not_permitted` or `over_capacity`, values an older coordinator reports as corrupt rows. From the release that added queue tuning, the database holds the tunings and policy events, and an older coordinator refuses it as written by a newer engine; a roster with scheduling bounds is refused by older engines too, so raise the roster's `minimum_engine_version` when you add bounds. Before upgrading, stop the coordinator and back up the state directory (above); to go back, stop the coordinator, put that copy back, or restore a snapshot taken before the upgrade, and only then start the older binary. Tunings applied since the upgrade are then gone.

## Time sync

Clock offset is measured from signed heartbeats, with a metric and alert. Nodes outside the plus or minus 120 s tolerance are refused. Node bootstrap verifies time sync.

## Vault-node hardening

- A dedicated macOS user runs the vault; key blobs are mode 0600.
- No remote logins into the vault's own account. Restrict SSH on every node to named accounts with `AllowUsers`.
- FileVault on, protecting a powered-off machine.
- Only the vault service raises Touch ID prompts.
- Pin at least two release keys.
- Public-repository code never runs on a vault node.

Full hardening guide: to be written.

## RDMA and vault nodes

RDMA over Thunderbolt lets cabled peers access each other's memory directly, and a vault node holds unwrapped keys while unsealed.

| Deployment | Guidance |
|---|---|
| Small, vault node must also be a cluster member | Enabling RDMA on it is an accepted, documented risk. |
| Larger | Keep vault nodes out of RDMA-enabled cluster membership; run cluster jobs on non-vault nodes. |

While any vault node reports RDMA enabled, the vault console shows a standing warning naming the node and linking this guidance.

## Observability

Structured logs and basic job metrics exist from the first milestone. With the scheduling milestone, before the vault, the engine provides:

- a standard metrics endpoint,
- a ready-made Grafana dashboard,
- alert rules,
- a generic alert webhook.

Nodes report detected capacity, load, memory pressure, disk and heartbeat freshness; the coordinator reports queue health.

Core alerts decided so far:

- clock offset outside tolerance,
- disk space on log stores and partitions,
- lost node, outcome-unknown job, frequent retries in a class,
- a node reporting a result for an attempt it was never told to start,
- a new roster or engine default moving a scheduling setting in force, or a roster bounding one node liveness threshold so that the pair falls back to the engine defaults,
- secret age past the per-tier maximum.

The coordinator's decision log is the history of each job: every state change, and every attempt the coordinator fenced, with its time, node, attempt and a stable reason ([job queue](spec/job-queue.md#transitions)). The reasons are the planned labels for queue metrics.

Until the alert webhook exists, the coordinator logs every queue alert as a warning, with its details as metadata: a node reporting a result for an attempt it was never told to start, a moved scheduling setting and liveness thresholds at the engine defaults alike. Retention defaults are in [data-lifecycle.md](data-lifecycle.md). Metric names and alert thresholds: to be written.

## Environment hardening

Control-plane governance covers only work submitted through it; direct logins are covered by node hardening. Until network-policy enforcement is implemented and tested, only first-party code runs on the fleet. Container network guidance: `--network none` for jobs without secrets; allowlisted egress via a host-side proxy. Detailed guide: to be written.
