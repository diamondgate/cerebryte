# Cerebryte design reference

These documents describe the design of the Cerebryte engine: a dispatch front-end and orchestration engine for a small fleet of Apple silicon Macs.

**Status: designed; implementation at M0.** Implemented so far: signed objects; roster verification, storage, catch-up and checkpoints; a model gateway's sign-in and the message codec of the link it opens, and the coordinator's side of that link, over which it forwards the routed sessions it is sent ([link.md](spec/link.md)); the model gateway's library for development fleets, which enrolls as a node, keeps its roster through its own session with the coordinator and answers routed sessions with the route listing, and dials the link to the coordinator once it serves, over which those sessions reach it ([gateway.md](spec/gateway.md)); sealed boxes and prekeys, with every job payload sealed by its submitter to the nodes that may run it ([sealed-box.md](spec/sealed-box.md)); enrollment of worker nodes, the coordinator and operator devices through the coordinator, with keys in the Secure Enclave, approved for now by the development tooling's authority ([enrollment.md](spec/enrollment.md)); the coordinator's job queue and API, which stores published rosters and delivers them with heartbeats, serves the nodes' prekeys, routes enrollment messages, offers each job only to its recipients and answers reads inside encrypted sessions ([session.md](spec/session.md#over-the-api)) (spec in `Sources/CerebryteAPI/openapi.yaml`); the worker agent, which enrolls, heartbeats, publishes its prekeys, claims, verifies, opens and runs diagnostic jobs, reaching a coordinator on its own Mac over loopback, or on another Mac at the one address its listener is bound to ([worker.md](spec/worker.md)); the `cerebryte` command-line client, which enrolls an operator device and submits, lists, reads and cancels its jobs and reads the scheduling policy and the coordinator's metrics inside encrypted sessions, verifying each result the worker signed ([cli.md](cli.md)); and the coordinator's and the workers' metrics, read inside a session under `metrics.read`, or by a scraper on each Mac from a loopback listener of its own; each worker reports its metrics to the coordinator, signed, and a client can verify a report against its own roster ([metrics.md](spec/metrics.md#worker-reports)). Each page's status line says what of it is implemented; the rest describes decided design, not shipped behavior. Numeric defaults are starting values to be tuned with real runtime data, and items still undecided are listed in an "Open questions" section in the relevant document.

## Reading order

1. [architecture.md](architecture.md): goals, node roles, the authority principle, job placement, clients.
2. [permissions.md](permissions.md): grants, roles, ceremony levels, revocation.
3. [vault.md](vault.md): key hierarchy, unseal classes, standby, break-glass, leases.
4. [scheduling.md](scheduling.md): bands, tuning, reserves, pre-emption, reservations, deploys.
5. [protocol.md](protocol.md): encryption, signed objects, sessions, enrollment.
6. [failure-and-retries.md](failure-and-retries.md): heartbeats, fencing, retry safety.
7. [data-lifecycle.md](data-lifecycle.md): outputs, retention, caches, exports, logs.
8. [operations.md](operations.md): prerequisites, bootstrap, hardening, observability.

Setup guides: [Getting started](getting-started.md) and [Deployment](deployment.md). The command-line client: [cli.md](cli.md), and its conversational client: [tui.md](tui.md).

Wire-format specifications: [signed objects](spec/signed-object.md), the [roster document](spec/roster.md), the [job objects](spec/job-spec.md), [sealed boxes and prekeys](spec/sealed-box.md), [enrollment](spec/enrollment.md), [sessions](spec/session.md), the [links](spec/link.md) that carry routed sessions, the [relay](spec/relay.md), [metrics](spec/metrics.md) and the [model gateway's requests](spec/gateway.md). Behavior specifications: the [job queue](spec/job-queue.md), [grant evaluation](spec/grants.md), the [worker's checks](spec/worker.md) and the [backwards-clock guard](spec/time.md).

## Glossary

| Term | Meaning |
|---|---|
| Coordinator | Role that holds the queue and does scheduling and routing. It holds no authority. |
| Worker | Role that runs jobs. Workers pull work; they are never pushed to. |
| Vault | Role that holds secrets, issues leases and keeps the identity roster. Rooted in the Secure Enclave. |
| Verifier | Whoever acts on a signed request (a worker or the vault) and checks it before acting. |
| Operator device | An operator's Mac, enrolled as a client identity of kind `operator-device`. It submits, reads and cancels jobs with `cerebryte`, and runs none. |
| Roster | Signed list of enrolled identities, their grants and roles, release keys and version floors. |
| Grant | One permission plus a scope and a condition, listed in the roster. Verifiers check grants, never role names. |
| Ceremony level | What approval a secret tier requires: `auto`, `touch`, `template` or `deploy`. |
| Lease | A time-limited, attempt-bound delivery of a secret to a node, sealed to a short-lived key that the node's identity signs. Also the scheduler's term for a long-running service holding a node's memory. |
| Template | A job or session type registered at the vault console with Touch ID. Submitters fill typed parameters. |
| Session | Either an encrypted protocol session (two HPKE contexts from a signed handshake) or a supervised agent session. Context says which. |
| Band | One of five fixed scheduling priority levels. |
| Attempt | One offer of a job to one node, numbered per job. Fencing works on attempt numbers. |
| Outcome unknown | Something that may or may not have run, and so is never retried blindly: a `side_effects` job whose run was interrupted, which waits for the operator, or a client's request that got no answer. |
| Claim | A node's signed request for work, held open while it waits (long-poll). |
| Reservation | The single primitive behind gang runs and whole-node model services. |
| Epoch | Counter started by every vault promotion; nodes refuse leases from older epochs. |
| Break-glass | Offline encrypted export used to recover after losing every vault node. |
