# Operations

Status: designed, not yet implemented. Sections marked "to be written" are not yet specified. The goal is a guide a stranger can follow to bootstrap their own fleet, with example configs shipped in this repo.

## Hardware and OS prerequisites

- Apple silicon Macs, 1 to 8 on a LAN.
- macOS 26 or later on every node; iOS 26 or later for hardware-backed keys on iPhones.
- Cluster mode: macOS 26.2 or later and Thunderbolt 5 cabling in a ring, kept alongside normal Ethernet.
- Macs that may hold the deploy tier or be promoted to vault primary need their own Touch ID keyboard, not shared through a KVM.
- At most 2 concurrent macOS VMs per Mac under the macOS licence.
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
- secret age past the per-tier maximum.

Retention defaults are in [data-lifecycle.md](data-lifecycle.md). Metric names and alert thresholds: to be written.

## Environment hardening

Control-plane governance covers only work submitted through it; direct logins are covered by node hardening. Until network-policy enforcement is implemented and tested, only first-party code runs on the fleet. Container network guidance: `--network none` for jobs without secrets; allowlisted egress via a host-side proxy. Detailed guide: to be written.
