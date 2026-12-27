# Grant evaluation

Status: implemented in `CerebryteProtocol` (`Permission`, `GrantEvaluator`), with test vectors in [`spec/vectors/grants.json`](../../spec/vectors/grants.json), tier ceremonies included. The coordinator evaluates grants for the scheduling plane ([job-queue.md](job-queue.md#what-the-coordinator-checks)). The worker's checks of job specs and cancels evaluate `jobs.submit` and `jobs.cancel` the same way ([worker.md](worker.md)). The vault will evaluate the same way, against the same vectors.

A verifier asks one question: may this subject do this, on this, with this evidence, now? The answer comes only from the verified roster ([roster.md](roster.md)). It is a pure function of the roster, the request and the time. Allow or deny never depends on the order of roles, grants or bindings.

## Inputs

- **Permission:** one of the catalog below. A roster grant that names any other permission loads, but no operation asks for it, so it never matches.
- **Subject:** the roster id of the signer, or of the session peer for a read.
- **Attributes:** what the request acts on, per scope dimension: the job class, where the work lands (node labels), whether the object is the subject's own, the model route a model request names, and for a job spec the secret tiers and repositories its payload names ([job-spec.md](job-spec.md#payload)). A dimension the request does not supply is never covered by a grant that restricts it.
- **Evidence:** whether the request carries a presence signature by the subject itself, verified with the object, and the content hash of the roster the object's signers were resolved in, so another roster of the same version never counts. A presence signature by any other identity never counts. A read over a session carries no evidence. A repeat of an object already recorded is checked again in full, replay aside, so it carries the same evidence as the first copy ([job-queue.md](job-queue.md#ownership)).
- **Time:** the verifier's clock, in whole seconds.

## Catalog

| Permission | Scopes a grant may restrict | Floor | Bound to |
|---|---|---|---|
| `jobs.submit` | `job_classes`, `tiers`, `node_labels`, `repos` | by tier ceremony | anyone |
| `jobs.status.read` | `job_classes`, `own` | none | anyone |
| `jobs.cancel` | `job_classes`, `own` | none | anyone |
| `node.jobs.run` | `job_classes`, `node_labels` | none | nodes only |
| `node.heartbeat` | none | none | nodes only |
| `node.results.report` | none | none | nodes only |
| `node.route` | none | none | nodes only |
| `schedule.tuning.write` | none | `device` | anyone |
| `policy.read` | none | none | anyone |
| `roster.read` | none | none | anyone |
| `metrics.read` | none | none | anyone |
| `model.invoke` | `model_routes` | none | devices only |
| `node.model.serve` | none | none | nodes only |
| `model.usage.read` | `own` | none | anyone |

The floor is the condition the permission needs whatever the roster says. A floor set by tier ceremony depends on the tiers the request names ([Tier ceremonies](#tier-ceremonies)). `node.route` is held by the coordinator's identity and satisfies no operation: it carries ciphertext and authorizes nothing ([permissions.md](../permissions.md#roles)). `node.model.serve` is held by a model gateway and likewise satisfies no operation. Devices only means an `operator-device` or a `client-device`: the devices people hold.

### Tier ceremonies

The roster names the fleet's secret tiers and gives each one of four ceremony levels ([permissions.md](../permissions.md#ceremony-levels)). For `jobs.submit` the engine sets what each level requires; a roster cannot change it:

| Ceremony of a tier the request names | Requirement |
|---|---|
| `auto` | None. |
| `touch` | `device`: a presence signature by the submitter, from a key with at least one half held in hardware. |
| `template`, `deploy` | Never met by a direct submission: `template_required`. Such tiers are used only through templates registered at the vault console. |

A request needs the requirements of every tier it names, together with the grant's own condition: the strictest applies. Naming no tier needs nothing beyond the grant. Naming a tier the roster does not define is `unknown_tier`. A request that does not say which tiers it names cannot have the floor evaluated: `condition_not_supported`. That covers asking whether a subject holds `jobs.submit` at all, and any verifier that cannot see the tiers. The coordinator does not evaluate `jobs.submit`: tiers live in the payload, which it never reads.

For example, with tiers `routine` (`auto`), `guarded` (`touch`), `restricted` (`template`) and `release` (`deploy`): a job naming `routine` needs nothing; one naming `routine` and `guarded` needs a touch; one naming `guarded` and `restricted` is `template_required`, with or without a touch.

The roster refuses a grant of a cataloged permission that restricts any other dimension (`scope_not_allowed`), a binding whose scope restricts a dimension none of its role's permissions has (`scope_not_allowed`; a permission outside the catalog has no dimensions, so it never makes a narrowing allowed), a grant of a node-only permission with a condition other than `none` (`condition_not_allowed`), a node-only permission bound to an identity that is not a node (`node_only_permission_bound_to_non_node`), and a device-only permission bound to an identity that is not an `operator-device` or a `client-device` (`device_only_permission_bound_to_non_device`). The OpenAPI spec's permission registry lists exactly this catalog, plus `public` (operations anyone may call: the health check, and the enrollment operations a device calls before it holds a key the fleet knows) and `roster-signers` (operations whose authority is the signed object's own signers: publishing a roster or a checkpoint, [job-queue.md](job-queue.md#rosters), and the enrollment authority's operations, [enrollment.md](enrollment.md#routing)), and each operation's declared scopes and condition match its permission's entry. A guard test checks both.

## Steps

```mermaid
flowchart TD
  start([permission, subject,<br/>attributes, evidence, now]) --> roster{evidence from<br/>this roster?}
  roster -- yes --> floor{floor can be<br/>evaluated?}
  roster -- no --> erm[evidence_roster_mismatch]
  floor -- yes --> known{subject in<br/>roster?}
  floor -- tiers not given --> cns[condition_not_supported]
  floor -- tier not in roster --> ut[unknown_tier]
  known -- yes --> active{active and<br/>not expired?}
  known -- no --> us[unknown_subject]
  active -- yes --> any{any binding reaches<br/>a grant of it?}
  active -- no --> sna[subject_not_active]
  any -- yes --> live{any such<br/>binding live?}
  any -- no --> png[permission_not_granted]
  live -- yes --> covers{any live grant<br/>covers the request?}
  live -- no --> be[binding_expired]
  covers -- yes --> met{any covering grant's<br/>requirements met?}
  covers -- no --> oos[out_of_scope]
  met -- yes --> allowed([allowed])
  met -- no --> first[first covering grant's<br/>first unmet requirement]
```

1. Evidence from a signed object must have been checked against the roster being evaluated, by content hash; otherwise `evidence_roster_mismatch`, whatever the grants. No evidence, as for a read, fits any roster.
2. The permission's floor must be one this engine can evaluate for the request. A floor set by tier ceremony needs the tiers the request names (`condition_not_supported` if it does not say), and each of them must be in the roster (`unknown_tier`).
3. The subject must be in the roster (`unknown_subject`), `active` and not past its `expires` (`subject_not_active`).
4. Collect the grants of the permission reached through the subject's bindings. None: `permission_not_granted`. A binding counts through its `expires` second, and not after. If every one has expired: `binding_expired`.
5. A live grant covers the request when the grant's scope covers it and the binding's scope, if any, also covers it. A binding narrows only the dimensions the permission has, so one role can be narrowed per identity without breaking its other permissions; for example a `worker` binding narrowed by job class still lets the node send heartbeats. The same holds the other way: a role holding `node.jobs.run`, `node.heartbeat` and `jobs.status.read`, bound with the scope `{"own": true}`, loads because `jobs.status.read` has `own`, and the narrowing restricts only that permission; the node still runs every class its `node.jobs.run` grant allows. None covers: `out_of_scope`.
6. A covering grant allows when all of its requirements are met: the permission's floor (for a tier floor, every named tier's) and the grant's own condition. Any one allowing grant allows. Grants never combine: one grant must cover every dimension and meet every requirement by itself.
7. Otherwise the first covering grant, in roster order (bindings in order, then each role's grants in order), names the denial: its first unmet requirement, in the order `template_required`, `presence_required`, `presence_key_not_hardware`, `vault_approval_required`, `console_required`. `template_required` comes first because no touch can meet it, so it is the reason the client must act on.

## Scopes

An absent list is unrestricted. Each entry is an exact value or a prefix followed by a single trailing `*`. Values and entries are compared as UTF-8 bytes, with no case folding or Unicode equivalence. `build-*` covers `build-ios` and `build-` but not `build`; `build*` also covers `buildevil`, so prefixes should end with a separator. `*` alone covers every value. The roster refuses `*` inside tier names, role names and identity labels, job specs refuse it in `job_class`, `node_labels` and their payload's `tiers` and `repos`, and a model request refuses it in its `route` ([gateway.md](gateway.md#the-model-request)), so a value can never read as a pattern.

| Dimension | Covered when |
|---|---|
| `job_classes` | The request's job class matches an entry. |
| `node_labels` | At least one of the request's labels matches an entry. An empty label set is not covered. For running work, the labels are the node's own roster labels: the grant confines where the work lands. |
| `model_routes` | The route the request names matches an entry. A request that names no route is not covered. |
| `own` | `true` only: the object is the subject's own. The roster refuses `own: false` (`invalid_scope`). |
| `tiers`, `repos` | Every tier or repository the request names matches an entry. Naming none is covered: no tiers means no secrets, and no repos means none used. A request that does not supply the dimension is not covered. A repository is a lowercase `host/owner/name` ([job-spec.md](job-spec.md#repository-names)). Each `repos` entry is a [repository pattern](#repository-patterns). |
| `templates`, `endpoints` | No operation supplies these yet, so a grant restricting them covers nothing. |

### Repository patterns

A `repos` entry is one of:

- a repository name, such as `github.com/example/app`;
- `*`, which covers every repository;
- a host, or a host and owner, followed by `/*`: `github.com/*` covers every repository on that host, and `github.com/example/*` every repository of that owner.

In a repository pattern, `*` stands only alone or right after a `/`. The roster refuses any other entry as `invalid_pattern`, including `github.com*`, `git*`, `github.com/example*` and `github.com/example/app-*`. Matching is bytewise, so a prefix that ends part way through a segment also covers look-alike hosts, owners and names: `github.com*` covers `github.com.attacker.example/o/r`, and `github.com/example*` covers `github.com/example-attacker/app`.

A verifier cannot correct a roster's patterns, since the vault's signature covers the exact bytes: it refuses the roster. Tooling that writes rosters should catch such an entry before it is signed, warn about what it would also cover, and suggest the form that ends at a `/` (`github.com/*` for `github.com*`, `github.com/example/*` for `github.com/example*`).

## Conditions

| Condition | Met when |
|---|---|
| `none` | Always. |
| `device` | The request carries a presence signature by the subject, and the subject's presence key has at least one half held in hardware in its protection record. A presence key held wholly in software proves no touch: `presence_key_not_hardware`. |
| template only | Never by a direct request: set by a `template` or `deploy` tier the request names ([Tier ceremonies](#tier-ceremonies)). Not a grant condition a roster can write. |
| `vault` | Never outside the vault: no vault approval evidence exists yet. |
| `console` | Never remotely: console operations happen only at the vault console. |

## Denial reasons

Stable strings, returned as the `reason` of a 403 Problem or a worker's refusal, and suitable as metric labels: `evidence_roster_mismatch`, `condition_not_supported`, `unknown_tier`, `unknown_subject`, `subject_not_active`, `permission_not_granted`, `binding_expired`, `out_of_scope`, `template_required`, `presence_required`, `presence_key_not_hardware`, `vault_approval_required`, `console_required`.

## Test vectors

[`spec/vectors/grants.json`](../../spec/vectors/grants.json) holds the roster's `tiers` and `roles` in the roster format, `identities` without keys (each with `id`, `kind`, `bindings`, `status`, optional `expires` and an optional `presence_key_protection`), and a list of cases. Each case names a `permission`, a `subject`, the time `at`, whether the request carries the subject's own presence signature (`presence`) and, optionally, `attributes` (`job_class`, `node_labels`, `own`, `tiers`, `repos`, `route`). Attributes without `tiers` name no tier set, which a tier floor cannot evaluate. The top-level `roster_content_hash` (hex) stands for the content hash of the roster the file describes; a case's signatures were checked against that roster, or against the one named by `evidence_roster_content_hash` when present. With attributes, evaluate the request; without, ask whether the subject holds the permission whatever the scope. `expect` is `allowed` or a denial reason. The file holds no keys, so the Swift tests generate it deterministically and fail if it differs from what they would write; regenerate with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write`.
