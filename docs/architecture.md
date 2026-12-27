# Architecture

Status: designed; partly implemented at M0: signed objects, rosters (verification, storage, catch-up and checkpoints), sealed job payloads, the coordinator's job queue and API, enrollment of workers, the coordinator and operator devices with keys in the Secure Enclave, encrypted sessions, the worker agent, which runs diagnostic jobs for a coordinator on its own Mac or another, the coordinator's listener on loopback or on one address beyond it, and the CLI's first commands. See each page's status line.

## Goals

Cerebryte queues and dispatches heterogeneous work on a small fleet of Apple silicon Macs (1 to 8 on a LAN): builds, test suites, data-analysis batches, local-LLM jobs and CI runner leases. It can gang-schedule the whole fleet into one MLX distributed-inference cluster (RDMA over Thunderbolt 5, macOS 26.2+) and dissolve it back into general-purpose workers.

Design stance: a thin, first-party control plane over proven primitives. At 2 to 8 nodes, bending a general-purpose scheduler around gang scheduling and model leases is more work than owning a small one.

## Non-goals

- Not a Kubernetes replacement.
- Not multi-tenant.
- Not for fleets beyond single-digit node counts.
- Production systems never depend on the fleet at runtime: no production path (ingest, cron, request handling) waits on a local model. Fleet agents may operate on production systems only through supervised-session controls.
- Out of scope for the vault: policy DSLs, dynamic database credentials, multi-operator unseal ceremonies. The design targets a single-operator fleet.

## Node roles

| Role | Responsibility |
|---|---|
| Coordinator | Queue (SQLite, no external services) and scheduling. Routes ciphertext. |
| Vault | Secrets, leases, roster, journal. Secure Enclave root of trust. |
| Worker | Runs jobs. Long-polls for jobs matching its labels. |

One Mac may hold several roles. A single-node fleet is valid; its one node is a vault node.

## Principle: the coordinator holds no authority

Every control action is signed by an enrolled identity and verified by whoever acts on it (worker or vault). The coordinator schedules and routes but cannot run unsigned work, stop work on its own word or release secrets. A compromised coordinator, relay or hosting account therefore cannot run unsigned work or release secrets: it can disrupt, and the coordinator sees each job's signed scheduling header, but never job bodies, parameters, leases or logs. Capability tiers are enforced by verifiers, not by the coordinator's word.

Rules that follow from this:

1. Control plane and vault are separate components, even when co-located.
2. The vault module's interface carries ciphertext only, so moving it to its own process is a deployment choice.
3. The control API, the envelope and the scheduling-state semantics are specified language-neutrally with test vectors, so a second coordinator implementation can conform.

## Job shapes

One scheduler handles four shapes:

1. Node-local batch: builds, tests, analysis. Ordinary queue semantics.
2. Services (leases): long-running LLM endpoints (MLX or llama.cpp, OpenAI-compatible). Leases on a node's memory and bandwidth that batch placement respects.
3. Interactive agent sessions: same lease shape as services.
4. Exclusive-cluster jobs: a distributed MLX run needs every member simultaneously. Members are selected by label (by default the nodes labeled `cluster`). Flow: drain, barrier, launch, dissolve.

Cluster mode shards memory; it does not pool it. A Thunderbolt 5 link (about 10 GB/s) is about 100 times slower than local memory bandwidth, so cluster mode unlocks models larger than one node's RAM but not throughput. Independent per-node serving remains the right tool for bulk inference. Ring cabling stays in place alongside normal Ethernet.

## Job placement and isolation

Placement is decided by who wrote the code, not only where it runs.

| Job | Runs in | Allowed on a vault node |
|---|---|---|
| Linux CI, data jobs, any untrusted code | Linux container (Apple `container`, one VM per container) | yes |
| Xcode/macOS CI, including outside code | Ephemeral macOS VM (Virtualization.framework, cloned from a prepared image; at most 2 concurrent macOS VMs per Mac under the macOS license) | yes |
| MLX and cluster runs via first-party signed job wrappers | Host (needs the real GPU and Thunderbolt 5) | yes, signed first-party job classes only |
| Untrusted code on the host | never | no |
| LLM-agent job class (receives no secrets) | Container only | yes |

Other points:

- Default container runtime is Apple's Containerization framework and `container` CLI; OrbStack or Colima are fallbacks.
- Linux VMs get no Metal. Model inference is always a native-host lease; containers pack into remaining CPU and RAM.
- Untrusted or high-error-rate work (for example local-LLM coding-agent harnesses) runs in containers with restrictive network policy. Jobs with no secrets use `--network none`; allowlisted egress needs a host-side proxy, because `--internal` still reaches the host's own LAN address.
- LLM-agent jobs never receive secret values. They may receive capabilities through a credential-injecting proxy, for allowlisted hosts and methods, from the lowest tier by default.
- Until network-policy enforcement is implemented and tested (egress, escape and no-route-to-host tests), only first-party code runs on the fleet.
- The control plane governs only work submitted through it. Direct logins are covered by node hardening guidance (see [operations.md](operations.md)).

### CI runners

GitHub Actions runners are a Cerebryte job class, not persistent registrations, so GitHub never becomes a second scheduler.

1. A `workflow_job` webhook (or API poll) signals queued work.
2. Cerebryte decides whether and where to run it, like any batch job.
3. It mints a single-use JIT runner (`generate-jitconfig`) on the chosen node. The runner takes one job and is discarded.
4. Workflow and ref are verified at mint time, so privileged runner labels can be limited to specific workflows on specific refs. GitHub's JIT config does not bind a runner to one job, so the runner re-verifies repo, workflow, ref and event when its job starts.

Linux runners run in containers; macOS runners run in ephemeral macOS VMs, never directly on the host. Self-hosted runners for public repositories are an operator setting, default off. Fork pull requests are a separate setting, also default off. Public-repository code never runs on a vault node, with no override. Draining a fleet for a gang run means stopping minting and waiting for in-flight jobs.

## Components and request flow

```mermaid
flowchart TB
  subgraph Clients
    CLI[CLI]
    APP["macOS app: workstation and vault console"]
    MCP["MCP server for agents"]
    MOB["Mobile app, later"]
    WEB["Web UI, later, view-only"]
  end
  API["Control API: one OpenAPI surface"]
  subgraph Fleet
    COORD["Coordinator: queue and scheduling"]
    VAULT["Vault: secrets, roster, journal"]
    W1["Worker"]
    W2["Worker"]
  end
  CLI --> API
  APP --> API
  MCP --> API
  MOB --> API
  WEB --> API
  API --> COORD
  W1 -- "long-poll" --> COORD
  W2 -- "long-poll" --> COORD
  W1 -- "lease request" --> VAULT
  COORD -. "routes ciphertext" .-> VAULT
```

```mermaid
%%{init: {"sequence": {"diagramMarginX": 160}}}%%
sequenceDiagram
  participant C as Client
  participant Q as Coordinator
  participant W as Worker
  participant V as Vault
  C->>Q: signed job spec:<br/>signed scheduling header,<br/>body encrypted to worker
  Q->>Q: queue and place using header only
  W->>Q: long-poll for jobs<br/>matching labels
  Q-->>W: job spec
  W->>W: verify signature, grants,<br/>roster and expiry
  W->>V: signed lease request
  V->>V: verify grants, ceremony<br/>level, entitlements
  V-->>W: lease sealed to a short-lived key<br/>signed by the worker identity, with TTL
  W->>W: run in container or VM
  W-->>Q: signed heartbeats, status,<br/>signed log head
  C->>W: fetch logs, served from the worker
```

## The direct listener

The coordinator's control API listens on one address. By default that is a loopback address, so only processes on the coordinator's own Mac reach it. Given `serve --host` with one address of one of the Mac's interfaces, it listens there instead, so workers and operator devices on other Macs reach it directly, over the local network or an operator VPN. It never binds a wildcard, which would listen on every interface, including ones nobody chose, nor a name, which says nothing of the interface it would be ([Operations](operations.md#coordinator-settings)).

Where it listens changes who can reach it, never what it answers. No caller is trusted for its address, and the network is trusted with nothing but carrying the traffic. Every read and every signed request travels inside an encrypted session, except five signed objects that authenticate themselves: the directory read, which a client needs before it can check a handshake, and the authority's roster, roster checkpoint, clock reset and relay admission record. Outside a session it answers only those, the handshake, enrollment and the health check ([session.md](spec/session.md#use)). The connection limits hold on either listener ([Operations](operations.md#connection-limits)).

```mermaid
flowchart TD
  W["Worker<br/>on another Mac"] --> L
  D["Operator device<br/>on another Mac"] --> L
  L["Direct listener:<br/>one address, plain HTTP"] --> B["Connection limits:<br/>total, per peer,<br/>read deadline, idle,<br/>answer rate and cap"]
  B --> R{"Inside a<br/>session?"}
  R -- "yes" --> S["Frame opened under<br/>the session's keys,<br/>answered by the<br/>operation's handler"]
  R -- "no" --> E{"Handshake, enrollment,<br/>health, or a signed<br/>exception?"}
  E -- "yes" --> X["Answered: each is<br/>public or checks itself"]
  E -- "no" --> N["401 session_required,<br/>before the body is read"]
  S --> Q["Queue and scheduling"]
  X --> Q
```

### What someone on the network can and cannot do

Someone who can reach the listener's address, or see and change its traffic, on the local network or the VPN:

- **Can read** what travels outside a session: the hello and the accept of each handshake, which show the fleet id and both parties' roster ids; the rosters and checkpoints of directory reads and of the authority's publications, with every identity's id, kind, owner, device class, labels, roles and public keys, and the nodes' prekeys; enrollment's token and request ids; and the size and timing of every frame ([session.md](spec/session.md)). So keep roster ids random and labels free of anything you would not show there.
- **Can deny service.** It can hold connections open up to the listener's limit, so that new connections wait until those close; clients already holding their connections ride through. To hold one with answers waiting, it must read them at the listener's rate, and connect again at its cap unless it asks for one answer at a time. It can reset or drop connections to break single exchanges, and delay traffic, which widens clock estimates until a node is too uncertain to be given work: a denial, as dropping its traffic is. With a token id it saw, it can use up the token's one request before the device sends, and with a request id, read the sealed enrollment response. It can stop an `enroll`, or let it go on, by changing the unsigned clock times of the enrollment authority read ([time.md](spec/time.md#enrollment)). Each kind of junk it sends is refused, counted and bounded ([Operations](operations.md#connection-limits)).
  - It can keep the cap on unauthenticated signature checks full with junk or replayed signed objects. Each costs one check, and a copy of the enrollment authority's prekey, which anyone can read, costs two. Legitimate hellos and directory reads are then refused `verification_busy`, with `Retry-After: 1`, and must be sent again ([Operations](operations.md#the-cap-on-verifications)). This costs availability only: nothing it sends that way changes what the coordinator holds.
- **Cannot** read a request, an answer or a job's payload inside a session; forge an answer, a roster, a result or a time measured in a session; end a session by sending frames into it; spend an identity's request or handshake budget without its key; or enroll a device, approve an enrollment, or replace an answer.

Everything it can do costs availability or reads metadata. Nothing it can do gives it control, which the signatures and the session keys keep.

## Clients and interfaces

Every interface is a client of the same OpenAPI API. No undocumented or hidden endpoints. The one other surface is node-local and documented the same way: a process's metrics scrape listener, the coordinator's or a worker's, off by default, on a loopback address of its own Mac only and never relayed, which serves that process's metrics as text to a scraper holding the token on that Mac and nothing else (`Sources/CerebryteLocalAPI/openapi.yaml`, [permissions.md](permissions.md#node-local-operations)).

| Client | Status | Notes |
|---|---|---|
| CLI | v1; in part at M0 | Commands at M0: `enroll`, `whoami`, `submit`, `status`, `jobs`, `cancel`, `policy`, `metrics` ([cli.md](cli.md)), from an enrolled operator device, one encrypted session per command. Planned: `logs`, `drain`, `seal`, `unseal`. |
| Conversational client (`cerebryte tui`) | in part at M0 | A terminal chat on the operator's Mac: a model picks API operations, the client runs them under the device's identity, and changes are approved at a prompt unless a rule of yours allows them ([tui.md](tui.md)). One encrypted session per tool call. |
| Native macOS app | v1 | Workstation mode: fleet health dashboard, queue, logs, templates, menu-bar status, notifications. Vault console mode: used locally on the vault Mac for approvals, enrollment fingerprint comparison, role and policy changes, deploy windows, schedules and seal/unseal. The console is the first security-critical screen set and arrives with the vault. |
| MCP server | optional | Exposes `submit`, `status`, `results` so coding agents can dispatch work. The agent gets its own identity limited to job classes without secrets. |
| Mobile | after the vault | iOS and iPadOS first. Mobile devices enroll as first-class identities. Consequential actions require Face ID, Touch ID or the passcode. Its cryptography runs in a small native module built on CryptoKit, sharing the engine's Swift protocol code, so keys live in the Secure Enclave. |
| Web UI | later | View-only at first, because browsers cannot produce the fleet's post-quantum signatures. |

The conversational client is put together like this. The model only proposes calls; the permission rules, the operator and the client's own signing decide what happens:

```mermaid
flowchart TD
  U["Operator"] --> T["Terminal UI"]
  T --> L["Conversation loop"]
  L --> P["Permission rules<br/>allow, ask, deny"]
  L --> R["Model router"]
  R --> M["Anthropic provider"]
  P -- "allowed or approved" --> H["Tool handlers"]
  P -- "ask" --> A["Approval card<br/>in the terminal"]
  A -- "approved" --> H
  H --> C["Client: session,<br/>signing, verification"]
  C --> CO["Coordinator"]
```

The control API assumes nothing about the transport: no LAN trust, no mDNS dependency, usable unchanged over an end-to-end-encrypted relay. Vault seal/unseal and high-ceremony release are never remotely drivable. The envelope and protocol are owned by this repo; a relay implements transport only.

## Optional cloud coordinator (design point, not scheduled)

A deployment mode could run the coordinator (queue, scheduling, web UI) cloud-native instead of on a Mac. The rules above keep this possible. The vault stays on Macs, rooted in the Secure Enclave, in every deployment mode. If a hosted coordinator is ever offered, customers run their own vault and workers on their own Macs and the hosted service never holds customer secrets.

## Implementation approach

- Swift throughout the engine (coordinator, worker agent, CLI, vault), because post-quantum Secure Enclave keys are reachable only through CryptoKit.
- One SwiftPM package with separate targets for coordinator, worker, CLI, shared core and protocol/crypto. Swift 6 language mode, strict concurrency.
- Linux-portable core: scheduler, queue, API handlers and envelope build and test on Linux in CI. Apple-only code sits in separate targets behind protocols.
- Spec-first OpenAPI 3.1 with generated server stubs and client types; CI checks drift.
- Language-neutral envelope spec with JSON test vectors, including negative cases.
- A Linux coordinator or worker is a future design point, not planned within about 2 years.

## Milestones

| Milestone | Content |
|---|---|
| M0 | Control-plane skeleton: queue, worker agent, CLI, node keypairs and enrollment, signed and encrypted control requests; structured logs and basic job metrics. |
| M1 | Scheduling semantics; fleet health (detected capacity, load, memory pressure, disk, heartbeat freshness, queue health), metrics endpoint, Grafana dashboard, alert rules and alert webhook; macOS app v0 (health dashboard, menu-bar status, notifications). |
| M2 | Vault v1 (storage, leases, seal/unseal, break-glass) and the vault console in the macOS app; signed and notarized binaries with a Developer ID. |
| After M2 | iOS/iPadOS app; log and audit forwarding. |
| Later | Web UI, view-only at first. |

The full milestone plan will be published here as it is finalized.

## Open questions

- Queue/worker protocol details: artifact handling. (Decided: long-poll transport and the job spec schema, in [protocol.md](protocol.md#job-objects-and-transport).)
- Webhook ingestion for `workflow_job`: a small edge function forwarding to a poll queue, or direct API polling.
- MCP server surface: which verbs, and how results stream back.
- Web client post-quantum story: browser passkeys sign with P-256 only.
- Contribution hygiene (DCO check, CONTRIBUTING.md, dependency-license scan) is to be in place before the first external PR.
