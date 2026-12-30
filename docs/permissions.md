# Permissions

Status: designed. Grant evaluation is implemented ([spec/grants.md](spec/grants.md)), tier ceremonies for `jobs.submit` included. The coordinator evaluates the scheduling-plane permissions below. Workers check every job spec they are offered and every cancel relayed to them ([spec/worker.md](spec/worker.md)). The vault is not built yet.

## Grants

Authority is a list of grants in the signed roster. A grant is a permission, a scope and a condition. Verifiers check grants, never role names.

The condition applied is the strictest of three: the permission's floor, the tier's ceremony level and the grant's own condition. A roster can tighten, never loosen.

A request is allowed when one grant reached through one live binding covers all of it and has all of its conditions met. Grants never combine, and a binding's scope can only narrow its role. The exact rules, scope matching, conditions and denial reasons are in [spec/grants.md](spec/grants.md), with test vectors every verifier runs.

## Roles

A role is a named list of grants.

| Role | Notes |
|---|---|
| operator-admin | Built in. |
| operator-submit | Built in. Additional operators get submit-level roles only. A development fleet's holds `jobs.submit`, `jobs.status.read` and `jobs.cancel` on its own jobs, `roster.read`, `policy.read` and `metrics.read`. |
| client | Built in. |
| agent | Built in. Coding agents and the MCP server get their own identity, limited to job classes without secrets. |
| worker | Built in. The node permissions (`node.jobs.run`, `node.heartbeat`, `node.results.report`), bound only to nodes and narrowed per node by job class and labels, and `roster.read`. |
| coordinator | Built in. `node.route` and `roster.read`, for the coordinator's own identity, a node of its own ([enrollment.md](spec/enrollment.md#the-coordinator)); bound only to nodes. |
| model-gateway | Built in. `node.model.serve`, `node.heartbeat` and `roster.read`, for a model gateway's identity, a node of its own; bound only to nodes. It is never a vault node, and under production trust never the coordinator ([roster.md](spec/roster.md#identities)). |
| custom | Operator-defined, fine-grained, edited only at the vault console. |

Every built-in role holds `roster.read`, with no scope: a submitter needs the rosters and the nodes' prekeys to seal a job's payload, and the roster holds public keys, grants, labels and tier names, never a secret. Built-in roles are written out in full in the roster, so any change to what a role allows is a visible change the operator approves at the vault console. Console-only permissions can never be bound to a remote identity, and node permissions only to nodes, with the condition `none`, since nodes act unattended. `model.invoke` is bound only to the devices people hold, an `operator-device` or a `client-device`. A binding may narrow its role only on dimensions the role's cataloged permissions have, so a narrowing never silently narrows nothing. Workers hold their own entitlements (which job classes and tiers they may receive), checked by the vault on every lease; the coordinator places work only where a node's `node.jobs.run` grant allows it.

## Ceremony levels

Operators name their own secret tiers and assign each one of four ceremony levels.

| Level | Requires |
|---|---|
| `auto` | Nothing beyond the grant; auto-lease while unsealed. |
| `touch` | Touch ID on the submitting device. |
| `template` | Submission only through a template or session type registered at the vault console. Submitters fill typed parameters. |
| `deploy` | A template plus an open deploy window. |

Lower tiers can be submitted directly (with Touch ID on the submitting device above the lowest tier). The highest tiers can be used only through templates registered at the vault with Touch ID.

## Console-only operations

These can never be granted remotely, whatever the role:

- seal and unseal
- Touch ID approvals
- roster and policy changes, including the scheduling bounds within which an operator device may tune the queue
- enrollment approval (with fingerprint comparison)
- reinstatement and final revocation
- secret writes to tiers above `touch`

Requests that need presence at the vault wait as pending and are approved from the vault console.

## Invariants roles cannot override

- The deploy tier's Touch ID requirement.
- Public-repository code never runs on a vault node.
- The highest tiers and the LLM-agent job class never cache leases.
- LLM-agent jobs never receive secret values.
- Console-only operations stay console-only.
- The coordinator holds no authority: nothing is allowed because of who relayed it, and `node.route` satisfies no other permission.
- A model gateway holds no authority over the fleet: `node.model.serve` satisfies no other permission.

## Revocation and suspension

- Any device of the same owner can suspend another immediately.
- Reinstatement and final revocation are console-only.
- An operator identity can request revocation remotely.

## Roster staleness

Nodes refuse new work when they have not heard from the vault within a bound. What is measured is the age of the newest roster checkpoint a node holds for its current roster: a vault-signed statement that the roster was current at the checkpoint's `issued_at` ([roster.md](spec/roster.md#checkpoints)). The vault signs one every 5 minutes and with every roster. A roster is not its own checkpoint, so a node that adopts a newer roster is stale until the checkpoint for it arrives, normally in the same heartbeat reply.

| Work | Bound (inclusive) |
|---|---|
| Secret-bearing | 15 minutes |
| Other | 24 hours |

A checkpoint dated ahead of the node's clock, within the 120-second tolerance, counts as age 0.

```mermaid
flowchart TD
  held{holds a roster?}
  held -- yes --> cp{checkpoint naming<br/>that roster?}
  held -- no --> none[no work]
  cp -- yes --> fresh{age ≤ 15 min?}
  cp -- no --> none
  fresh -- yes --> all[all work]
  fresh -- no --> day{age ≤ 24 h?}
  day -- yes --> other[work without secrets]
  day -- no --> none
```

The coordinator is not an acting verifier, so it refuses nothing on a stale roster: it reports the age of its own checkpoint and raises an alert when it crosses a bound ([operations.md](operations.md#observability)). Workers apply the bounds: a worker claims nothing without a checkpoint for its roster within the bound for work without secrets, refuses an offer past the bound for its work (`roster_stale_for_work`), and raises `roster_stale` as each bound is crossed ([worker.md](spec/worker.md#claiming)).

Workers trust a signed roster of identities and roles, not a single pinned coordinator key.

## Images

Images for secret-bearing job classes must be built by the fleet's own build job from a recipe in the repo, verified by digest against a signed build record. Other classes may use any digest-pinned image. Changes are journaled with rollback.

## Supervised agent sessions

Supervised sessions use short-lived session certificates signed by the operator's presence key. Live approval of a denied call covers read endpoints only. Fleet agents may operate on production systems only through these controls.

A session certificate names the fleet, the session, the session type (registered at the vault console) and its hash, the parent operator, the agent identity, a fresh session key and the roster version. It expires no later than the session type's maximum (default 2 hours) and is never renewed: a new session needs a new touch. It ends early on `sessions.end`, proxy restart, vault seal, or suspension of the operator, agent or proxy host. The session's key stays in the proxy; the agent holds only its channel to the proxy.

## `x-cerebryte-authz`

Every operation in the OpenAPI spec (`Sources/CerebryteAPI/openapi.yaml`) declares its required permission with the `x-cerebryte-authz` extension: the permission, the grant scopes it is checked against, the strictest condition, the transport (`any`: answered on a direct connection and through the end-to-end-encrypted relay, though through a relay an operation of `session: optional` only inside a session; `direct`: never answered through a relay, inside a session or outside one, as for every enrollment operation and the relay admission record; each judged by the listener a request arrived on, its origin, never by anything the request claims, [session.md](spec/session.md#origin); `node-local`: served only on a listener of the process's own Mac, never on the control API's and never relayed, as for the metrics scrape, [below](#node-local-operations)), how it travels in an encrypted session (`session`: `required`, only inside one, for every read and every signed operation but five, the claim long-poll among them; `optional`, inside one or outside, for those five alone, the directory read and the roster, roster checkpoint, clock reset and relay admission record publications; `never`, for the session operations, enrollment and the health check; [session.md](spec/session.md#use)) and audit requirements, which roles verify it (`coordinator`, `worker`, `vault`, `session-proxy`, or, in the model gateway's document, `gateway`), and what is enforced today (`enforced`: `full` when every listed verifier that exists evaluates grants, `coordinator-grants` when the coordinator does and another listed verifier does not yet, or `kind-gates-only` for the signer's identity kind alone). A guard test refuses an operation without one, a permission missing from the spec's registry, a registry that differs from the compiled [catalog](spec/grants.md#catalog), scopes or a condition that differ from the permission's catalog entry, a state-changing operation whose request is not a signed object, other than the enrollment request, a sealed box a device sends before it holds a key the fleet knows, and a session frame, sealed in its session; a `session` use other than the one its kind of operation takes; and, in the coordinator's compiled routes, an operation a relay may not carry that the coordinator would answer through a relay, inside a session or outside one, or any operation it would refuse on its direct listener for its origin. Sessions record the origin they opened on, so the dispatcher refuses such an operation in a relayed session as the API does outside one, with 400 `transport_not_allowed`; tests hold both to the compiled routes. The enforcement table and the permissions reference are to be generated from the spec.

Permissions in the registry so far:

| Permission | Operations | Verified by |
|---|---|---|
| `public` | health, the session responder hint | |
| `handshake-signers` | open a session: authorized by the hello's own signer, any active identity, not a grant ([session.md](spec/session.md#handshake)) | coordinator |
| `session-peer` | send a session frame: sealed in a session its peer opened; each request it carries is checked as its own operation | coordinator |
| `roster-signers` | publish a roster or a roster checkpoint: authorized by the object's own signers, not a grant ([roster.md](spec/roster.md#checkpoints)); workers verify each roster and checkpoint themselves when a heartbeat reply brings it | coordinator |
| `prekey-signers` | publish a node's prekey: authorized by the object's own signer, an active `node` identity, not a grant ([job-queue.md](spec/job-queue.md#prekeys)); submitters check each prekey against their own roster before they seal to it | coordinator |
| `jobs.submit` | submit a job | worker, vault |
| `jobs.status.read` | read and list one's own jobs | coordinator |
| `jobs.cancel` | cancel one's own job | coordinator, worker |
| `node.jobs.run` | claim work, start an attempt (also by a heartbeat listing a standing offer) | coordinator |
| `node.heartbeat` | report liveness and capacity, and the worker's metrics ([metrics](spec/metrics.md#worker-reports)) | coordinator |
| `node.results.report` | report how an attempt ended | coordinator |
| `node.route` | none: it carries ciphertext and authorizes nothing, so no operation names it | |
| `schedule.tuning.write` | tune the queue within the roster's scheduling bounds, with a touch | coordinator |
| `policy.read` | read the scheduling bounds, the current tuning and the values in force | coordinator |
| `metrics.read` | read the coordinator's metrics, as JSON or as text, and a worker's report as it signed it, inside a session only ([metrics](spec/metrics.md#export)) | coordinator |
| `roster.read` | read the rosters and the nodes' prekeys, to seal a job's payload ([job-queue.md](spec/job-queue.md#the-directory)) | coordinator |
| `model.invoke` | none here: a model gateway's, on the routes a grant names ([below](#model-gateway-operations)) | |
| `node.model.serve` | none: a gateway holds it, and it authorizes nothing, so no operation names it | |
| `model.usage.read` | none here: a model gateway's, its usage journal, scoped by `own` ([below](#model-gateway-operations)) | |

The coordinator evaluates `jobs.status.read`, `jobs.cancel`, the node permissions other than `node.route`, `schedule.tuning.write`, `policy.read`, `metrics.read` and `roster.read`. `jobs.submit` is evaluated by the workers and the vault, and workers check cancels again ([spec/worker.md](spec/worker.md)). The worker agent runs those checks on every job it is offered and every cancel relayed to it, so `submitJob` and `cancelJob` are fully enforced; the vault will check `jobs.submit` too once it exists. The model gateway's permissions are in the registry because it lists the whole catalog; no operation of this document names them: the gateway's operations have a document of their own ([below](#model-gateway-operations)).

Each operation's annotation also says what is enforced today (`enforced`). Every operation is `full` today, and the guard test refuses any other level. The levels below `full` stay defined for an operation added before a verifier it lists exists; allowing one again means listing it in the guard, and such an operation must name the issue that completes it (`tracking`).

The coordinator's grant checks are scheduling-plane control only: they give it no authority over what runs, which the workers and the vault decide on the job spec and cancel they verify. A heartbeat can start a standing offer, so it is checked against `node.jobs.run` as well as `node.heartbeat` (its `also_requires`). A request checked under one roster and applied after the next was adopted is refused (`roster_changed`) and checked again under the new roster when it is sent again, so a revocation applies to every request applied after its roster is adopted. Which operation checks what is listed in [the job queue](spec/job-queue.md#what-the-coordinator-checks).

## Node-local operations

A process may also serve a node-local surface, on a listener of its own, described by a document of its own, `Sources/CerebryteLocalAPI/openapi.yaml`, with the same `x-cerebryte-authz` annotation. Its one operation is the metrics scrape, `getLocalMetrics` ([operations.md](operations.md#scraping-the-metrics)), which the coordinator, the worker and a model gateway each serve, of their own metrics, on their own Mac, so its verifiers are `coordinator`, `worker` and `gateway` ([operations.md](operations.md#worker-metrics), [operations.md](operations.md#gateway-metrics)). Its registry holds one value, `local-scrape`: the scrape token, which whoever can read the token file on the process's Mac holds. It is not a roster grant, and no grant reaches it. Its transport is `node-local`, and its session use `never`.

A guard test holds the node-local document to that: every operation annotated and fully enforced, `local-scrape` its only registry value, the scrape its only operation, read-only and outside any session; and the control API names neither `local-scrape` nor the `node-local` transport. `metrics.read` and `local-scrape` reach the same series: the roster governs the first, the file's permissions on the Mac the second.

## Model gateway operations

A model gateway's operations are described by a document of their own, `Sources/CerebryteGatewayAPI/openapi.yaml`, with the same `x-cerebryte-authz` annotation, since they travel only inside a routed session with a gateway and are never asked of the coordinator ([gateway.md](spec/gateway.md#operations)). Their verifier is `gateway`, their session use `required` and their transport `any`: the gateway has no listener, so whatever carries a session to it, every request reaches it inside one. Its registry holds `model.invoke` and `model.usage.read`. Its operations are `listModelRoutes`, which rests on `model.invoke` scoped by `model_routes`, evaluated once for each route the gateway serves, and the three of a model request: `startModelRequest`, `readModelStream` and `cancelModelRequest`, each resting on `model.invoke` for the request's route, evaluated again at each ([gateway.md](spec/gateway.md#model-requests)); and `getModelUsage`, which rests on `model.usage.read` scoped by `own`: the gateway first asks whether the peer holds a live grant of it, whatever its scope, then evaluates it with the request's `own` attribute true only for the peer's own identity, so a grant scoped `own` reads that identity's usage alone, and another identity's or the whole gateway's needs a grant with no scope ([gateway.md](spec/gateway.md#reading-the-journal)).

`startModelRequest` is the one operation of a class of its own: a signed body inside a session. Its body is the start body, `application/vnd.cerebryte.model-start`, a `model-request` object signed by the session's peer with the provider request it binds, never the control API's signed object; and it travels only in a session. The read and the cancel take no body: what they act on is the request the start's signature committed, for the peer the session proved, and a cancel can only lower what the provider bills, though against the budgets a canceled request counts at its reservation ([gateway.md](spec/gateway.md#settlement)).

A guard test holds the gateway's document to that: every operation annotated and fully enforced, its registry those two catalog permissions, its operations the listing, those three and the usage read, none of the control API's, the usage read resting on `model.usage.read` scoped by `own`, none resting on `node.model.serve` or `node.route`; the start the only operation with a body, which is exactly the start body, and in that class alone; each model request operation answering its one success or a `Problem`; and no schema closed to members it does not name; and the control API names no `gateway` verifier, nor the start body.

## Open questions

- Succession for the single operator runs through the offline recovery path; details are in [vault.md](vault.md).
- The full permission catalog and the contents of the built-in roles other than `worker` and `coordinator` are not yet defined.
