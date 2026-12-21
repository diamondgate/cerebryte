# cerebryte

Dispatch and orchestration engine for small Apple Silicon fleets — queued builds, tests, data jobs, gang-scheduled MLX cluster runs, JIT CI runners, and a first-party secrets vault.

> **Status: early implementation (M0).** The design is decided and documented in [`docs/`](docs/README.md). Implemented so far: signed objects; roster verification, storage, catch-up and checkpoints; grant evaluation; job payloads sealed end to end, from the submitter to the nodes that may run them; the coordinator's job queue and API, which delivers rosters to nodes with their heartbeats and routes enrollment; enrollment of worker nodes, the coordinator and operator devices, with keys in the Secure Enclave, approved for now by a development authority; encrypted sessions between clients and the coordinator; the worker agent, which verifies, opens and runs diagnostic jobs for a coordinator on its own Mac; the `cerebryte` command-line client ([docs/cli.md](docs/cli.md)), which enrolls an operator's Mac and submits, follows and cancels its jobs, verifying each result the worker signed; and the coordinator's and the workers' metrics, read from an operator's Mac, with each worker's signed report verifiable there, or by a scraper on each Mac ([docs/spec/metrics.md](docs/spec/metrics.md#export)). Nothing here is ready to run a fleet.

## What it is

Cerebryte turns a handful of Apple silicon Macs (1 to 8 on a LAN) into one fleet that queues and runs mixed work:

- **Batch jobs:** builds, test suites, data-analysis runs.
- **Model services:** long-running local LLM endpoints that hold a node's memory, which batch placement respects.
- **CI runners:** just-in-time GitHub Actions runners, in Linux containers or ephemeral macOS VMs.
- **Cluster runs:** the fleet gang-scheduled into a single MLX distributed run over Thunderbolt 5 RDMA, for models larger than one Mac's memory, then dissolved back into ordinary workers.
- **Secrets:** a built-in vault rooted in the Secure Enclave, leasing secrets to jobs for a limited time, with Touch ID required for the sensitive ones.

It is a thin, first-party control plane over proven primitives. It is not a Kubernetes replacement, it is not multi-tenant, and it targets single-digit node counts.

## How it is put together

```mermaid
flowchart TD
  CLI["CLI / macOS app / agents (MCP)"] -- "signed + encrypted" --> C["Coordinator: queue and scheduling, no authority"]
  C -- "ciphertext + signed scheduling header" --> W["Workers: containers, macOS VMs, signed host jobs"]
  W -- "signed lease request" --> V["Vault: Secure Enclave root, leases, roster, journal"]
  V -- "short-lived sealed lease" --> W
```

- **Three roles:** coordinator, worker and vault. One Mac can hold several, and a single-Mac fleet is valid.
- **The coordinator holds no authority.** Every action is signed by an enrolled identity and checked by the worker or vault that carries it out. A compromised coordinator, relay or hosting account can disrupt the fleet, but it cannot run unsigned work or release secrets.
- **Encryption ends at the node that acts.** Requests are post-quantum hybrid: ML-KEM/X25519 encryption via HPKE, and ML-DSA plus ECDSA signatures (RFC 10073). Routers see only what they need to route and schedule.
- **Code is placed by who wrote it.** Untrusted code runs only in containers or VMs. Public-repository code never runs on a vault node.
- **Hardware presence for what matters.** Vault seal and unseal, approvals, enrollment and policy changes happen at the vault Mac's console, with Touch ID.

## Documentation

| Page | Covers |
|---|---|
| [Design reference index](docs/README.md) | Reading order and glossary |
| [Getting started](docs/getting-started.md) | Prerequisites, build and test |
| [Deployment](docs/deployment.md) | From nothing to a working fleet |
| [Architecture](docs/architecture.md) | Goals, roles, job shapes, placement, interfaces, milestones |
| [Permissions](docs/permissions.md) | Grants, roles, ceremony levels, console-only operations, revocation |
| [Vault](docs/vault.md) | Key hierarchy, unsealing, Touch ID and deploy windows, standby, break-glass |
| [Scheduling](docs/scheduling.md) | Priority bands, tuning, reserves, pre-emption, gang runs, deploys |
| [Protocol](docs/protocol.md) | Encryption, signed objects, sessions, enrollment, push |
| [Failure and retries](docs/failure-and-retries.md) | Heartbeats, attempt fencing, retry safety |
| [Data lifecycle](docs/data-lifecycle.md) | Job outputs, retention, caches, exports, logs |
| [Operations](docs/operations.md) | Prerequisites, node bootstrap, hardening, observability |

The design discussion and decision records are in [issue #1](https://github.com/diamondgate/cerebryte/issues/1).

## Roadmap

| Milestone | Content |
|---|---|
| M0 | Control-plane skeleton: queue, worker agent, CLI, enrollment, signed and encrypted control requests |
| M1 | Scheduling semantics, fleet health monitoring and alerting, macOS app v0 |
| M2 | Vault v1 and the vault console |
| After M2 | iOS/iPadOS app, log and audit forwarding |

See [Architecture → Milestones](docs/architecture.md#milestones) for details.

## Requirements (planned)

- Apple silicon Macs on a current macOS release. Cluster mode needs macOS 26.2 or later and Thunderbolt 5.
- Its own Touch ID keyboard (not shared through a KVM) on any Mac that may hold the deploy tier or become the vault primary.
- To build from source: Swift 6.2 or later, from Xcode 26 or later (recommended) or the Command Line Tools. Running the tests with the Command Line Tools alone needs an extra flag; from M1, the macOS app needs full Xcode. The portable core also builds and tests on Linux. See [Getting started](docs/getting-started.md).

The full list is maintained in [Operations](docs/operations.md).

## Getting started and contributing

- [Getting started](docs/getting-started.md): prerequisites, clone, build, test and run what exists today.
- [Deployment](docs/deployment.md): from nothing to a working fleet, including your private ops repository (grows with each milestone).
- [Contributing](CONTRIBUTING.md): setup, DCO sign-off, and the rules for changes.

## License

[Apache License 2.0](LICENSE). Copyright 2026 Diamondgate Networks Inc.; see [NOTICE](NOTICE).
