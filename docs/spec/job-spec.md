# Job objects

Status: implemented in `CerebryteJobs` (`JobBodies.swift`, `JobObjects.swift`), with the scheduling tuning in `CerebryteQueue` (`Bodies.swift`), and the coordinator API in [`openapi.yaml`](../../Sources/CerebryteAPI/openapi.yaml). Workers check job specs and cancels with the same code ([worker.md](worker.md)).

The bodies of the signed objects that make up the job protocol: the submitter's job spec and cancel, the node's claim, start, heartbeat, result and metrics report, and the operator's tuning of the queue. Each is the body of a signed object ([signed-object.md](signed-object.md)), sent to the coordinator as the exact bytes with media type `application/vnd.cerebryte.signed-object`. How the coordinator acts on them is in [job-queue.md](job-queue.md).

## Encoding

Every body is I-JSON, under the same rules as the roster body ([roster.md](roster.md)): UTF-8, no byte-order mark, no duplicate member names (`duplicate_member_name`), ASCII member names (`non_ascii_member_name`), integers only, with no fraction or exponent (`non_integer_number`). Unknown fields are refused (`unknown_field`), and anything else that does not decode is `malformed_body`. Optional fields are omitted when absent, never `null`.

A body that decodes but breaks a rule on this page is refused as `invalid_body`, with a detail naming the field. Integers are between 0 and 2^53 − 1 unless stated otherwise. Labels, classes and reasons are tokens ([signed-object.md](signed-object.md#conventions)).

## Object types

| Object type | Signed by | Audience | Longest lifetime | Body limit |
|---|---|---|---|---|
| `job-spec` | operator device, client device or agent | `workers` | 86 400 s | 1 MiB |
| `job-cancel` | operator device, client device or agent | `workers` | 300 s | 64 KiB |
| `job-claim` | node | `coordinator` | 120 s | 64 KiB |
| `attempt-start` | node | `coordinator` | 120 s | 64 KiB |
| `heartbeat` | node | `coordinator` | 120 s | 64 KiB |
| `attempt-result` | node | `coordinator` | 600 s | 64 KiB |
| `node-metrics` | node | `coordinator` | 120 s | 64 KiB |
| `scheduling-tuning` | operator device, with its presence key | `coordinator` | 300 s | 64 KiB |

The lifetime is the header's expiry less its issue time; a longer one is `lifetime_too_long`. Body limits are on the whole signed object as sent; a larger one is refused with HTTP 413 `body_too_large` before it is parsed. Job specs and cancels are addressed to `workers` because the worker that runs the job verifies the same bytes again; the coordinator only passes them on.

Another identity kind signing an object is `wrong_identity_kind`.

## `job-spec`

```json
{
  "schedule": {
    "job_class": "build",
    "band": "batch",
    "node_labels": ["macos"],
    "resources": { "memory_bytes": 1073741824, "cpu_millis": 4000, "gpus": 0, "macos_vm_slots": 0 },
    "retry_safety": "idempotent",
    "max_runtime_seconds": 600
  },
  "payload": "<base64>"
}
```

| Field | Type | Rule |
|---|---|---|
| `schedule` | object | What the coordinator schedules on. |
| `schedule.job_class` | token without `*` | Required. Grant scopes match it by prefix, so it may not contain `*`. |
| `schedule.band` | `urgent`, `interactive`, `ci`, `batch`, `background` | Optional, default `batch`. `urgent` is refused for every submitter until job classes carry their bands; agents may use only `batch` and `background`. Both are `band_not_allowed`. |
| `schedule.node_labels` | array of tokens without `*` | Optional. Every label must be one of the node's roster labels. Duplicates are ignored. |
| `schedule.resources.memory_bytes` | integer | Required, more than 0. |
| `schedule.resources.cpu_millis` | integer | Optional, default 0. Recorded, not yet used for placement. |
| `schedule.resources.gpus` | integer | Optional, default 0; at most 1. |
| `schedule.resources.macos_vm_slots` | integer | Optional, default 0; at most 2. |
| `schedule.retry_safety` | `idempotent`, `side_effects`, `checkpointed` | Required. See [failure-and-retries.md](../failure-and-retries.md). |
| `schedule.max_runtime_seconds` | integer | Required, more than 0. Enforced by the worker. |
| `payload` | base64 string | Required, canonical base64 ([signed-object.md](signed-object.md#conventions)), or `invalid_body`. The [payload](#payload): a [sealed box](sealed-box.md) holding what the worker runs. The coordinator reads only the box's recipient list, never its contents. |

The job id is the lowercase hex of the object's content hash ([signed-object.md](signed-object.md#identity-replay-and-hashing)): it commits to the header and body, never to the signatures, so a re-signed or mirrored copy of the same object is the same job.

### Payload

The base64 holds a [sealed box](sealed-box.md) for the purpose `job-payload`, sealed to the [recipients](sealed-box.md#recipients) the submitter chose from its roster and bound to the job spec that carries it. Every payload is sealed, in every fleet, development fleets included: there is no cleartext form.

The coordinator reads only the box's header. A payload that is not a box is refused at submit as `payload_not_sealed`, and one whose header does not parse as `invalid_sealed_payload` (or `unknown_suite`), each with status 400. It keeps the recipient list with the job and offers the job only to those nodes ([job-queue.md](job-queue.md#recipients)).

Only a recipient opens the box, after it has checked the job spec as a whole ([worker.md](worker.md#verifying-a-job-spec)). Its plaintext decodes to this object under the same encoding rules as every body:

```json
{
  "tiers": ["routine"],
  "repos": ["github.com/example/app"],
  "task": { "kind": "diagnostic", "run_seconds": 5, "exit_code": 0 }
}
```

| Field | Type | Rule |
|---|---|---|
| `tiers` | array of tokens without `*` | Optional, default none; at most 16 entries, counted as listed, duplicates included. Duplicates are then ignored. The secret tiers the job will lease. Grants restrict them by the `tiers` scope, and each tier's ceremony sets the condition `jobs.submit` needs ([grants.md](grants.md#tier-ceremonies)). Until leases exist, the worker refuses a job naming any tier (`leases_unavailable`). |
| `repos` | array of [repository names](#repository-names) | Optional, default none; at most 16 entries, counted as listed, duplicates included. Duplicates are then ignored. The repositories the job uses, for example `github.com/example/app`. Grants restrict them by the `repos` scope, matched as bytes. |
| `task` | object | Required. A built-in task, selected by `kind`. |
| `task.kind` | token | Required. `diagnostic` is the only kind so far. |
| `task.run_seconds` | integer | For `diagnostic`: required, 0 to 86 400. How long the task waits. |
| `task.exit_code` | integer | For `diagnostic`: required, 0 to 255. The exit code it reports. |

#### Repository names

A repository name is `host/owner/name`, entirely lowercase, so each repository has exactly one spelling and a grant's prefix cannot be dodged by case or by path tricks:

- exactly three segments, separated by `/`;
- each segment is non-empty and uses only `a-z`, `0-9`, `.`, `_` and `-`;
- no segment is `.` or `..`;
- at most 255 bytes in all, like any token.

So `github.com/example/app` and `git.example.org/team-1/my_repo.git` are names. `GitHub.com/example/app`, `github.com/example`, `github.com/example/app/x`, `github.com/../app`, `github.com//app` and anything with `\`, `?`, `#`, `%`, a space or `*` are not. Write a host's mixed-case names in lowercase. A payload naming anything else is refused as `invalid_payload`.

`diagnostic` uses no network, files or processes. It waits, then reports its exit code, so it shows a node can run work and nothing more. A task whose `kind` this engine does not know still decodes, members unread, so the worker refuses it as `unsupported_task` rather than as a broken payload.

The engine reserves the job-class prefix `cerebryte.`. Each built-in task runs only as its own class there, and that class runs nothing else: `diagnostic` runs only as `cerebryte.diagnostic`.

A payload that breaks a rule is refused by the worker as `invalid_payload`. The detail is the decoding reason (`malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field`) or the rule broken. Since the coordinator never reads what a box holds, a broken payload is never a submit error.

## `job-cancel`

```json
{ "job_id": "<64 lowercase hex digits>" }
```

The job id must equal the one in the request path (`path_body_mismatch`). Only the job's submitter may cancel it. The worker running the job checks the same bytes before it stops anything ([worker.md](worker.md#verifying-a-cancel)).

## `job-claim`

```json
{ "wait_seconds": 25 }
```

`wait_seconds` is 0 to the queue's `maximum_claim_wait_seconds`, 25 by default: how long the coordinator may hold the request open waiting for work. The limit can be tuned ([`scheduling-tuning`](#scheduling-tuning)), so every heartbeat reply carries the limit in force; a claim above it is `invalid_body`.

## `attempt-start`

```json
{ "job_id": "<64 lowercase hex digits>", "attempt": 1 }
```

Both must equal the request path (`path_body_mismatch`). Attempt numbers start at 1.

A worker runs an attempt only once told `started`: this request answered with HTTP 200, or a heartbeat reply of `started` for the attempt. A result (other than `refused`) for an attempt never told `started` is a protocol violation, recorded against the node ([job-queue.md](job-queue.md#offers-that-lapse)).

## `heartbeat`

```json
{
  "capacity": { "memory_bytes": 17179869184, "cpu_millis": 8000, "gpus": 1, "macos_vm_slots": 2 },
  "running": [{ "job_id": "<64 lowercase hex digits>", "attempt": 1 }],
  "clock": {
    "state": "quarantined", "high_water": 1767225600,
    "applied_reset": "<base64 of the 32-byte content hash>",
    "sent_at_milliseconds": 1767225600250,
    "last_exchange": { "sent_at_milliseconds": 1767225585180, "received_at_milliseconds": 1767225585221 }
  }
}
```

`capacity` is what the node detects it can allocate to jobs, all four fields required; `gpus` is at most 1 and `macos_vm_slots` at most 2. `running` lists every attempt the node has started and not yet reported; it may be empty, and lists at most 256 distinct attempts (duplicates are ignored). Listing an offer asks to start it, and is never a violation in itself. The reply answers each listed attempt with `started`, `withdrawn` or `stop` and a reason ([job-queue.md](job-queue.md#fencing)); the worker runs an offer only once told `started`, and never runs a `withdrawn` one.

`clock` is required: the state of the node's clock guard (`ok`, `holding`, `behind`, `unconfirmed` or `quarantined`) and its mark, `high_water`, in whole Unix seconds, an I-JSON integer ([time.md](time.md#states)), when the node signed the heartbeat, `sent_at_milliseconds`, and, once the node has applied a [reset](time.md#reset), `applied_reset`: the content hash of the latest it applied, canonical base64 ([signed-object.md](signed-object.md#conventions)), 32 bytes. Inside the signed body, it is the node's own word: the coordinator relays a reset only of the mark a heartbeat reports, to a node that reports `behind`, and accepts a heartbeat older than the last only when it names a reset held for its node ([time.md](time.md#delivery)); the node checks a reset against its own mark again. `sent_at_milliseconds` is when the node signed the heartbeat, in whole Unix milliseconds, an I-JSON integer in the second of the header's `issued_at`, or the heartbeat is refused `invalid_body`. `last_exchange` is the node's two times of its last heartbeat the coordinator took and answered with its times, never of a refusal, nor of one signed before a step of the node's clock that its guard saw since: when it was signed, `sent_at_milliseconds`, and when its answer arrived, `received_at_milliseconds`, both I-JSON integers, the second no earlier than the first (`invalid_body` otherwise). A worker sends it once it has one; it is not required. Together with the coordinator's own times they measure the node's clock ([time.md](time.md#measurement)), which is never judged by the header's `issued_at` alone. `state`, `high_water` and `sent_at_milliseconds` are required, so a heartbeat without `clock`, with `"clock": null`, or whose `clock` lacks one of them or holds a `null` for one, is refused `malformed_body`; a `null` for an optional member, or an unknown member, is refused `unknown_field`, as in every signed body but the session accept ([session.md](session.md#the-accept)). Later members it may gain are optional, so a heartbeat without them stays valid. The vectors in [`spec/vectors/heartbeat.json`](../../spec/vectors/heartbeat.json) give heartbeat bodies as exact bytes, with and without `clock`, `applied_reset`, `sent_at_milliseconds` and `last_exchange`, with an `applied_reset` that is not canonical base64 among them, and the clock a coordinator takes from each or the reason it refuses the body.

## `node-metrics`

```json
{
  "run_id": "<32 lowercase hex digits>", "started_at": 1800000000, "sequence": 3, "collected_at": 1800000120,
  "samples": [{ "name": "worker_offers_total", "labels": { "result": "admitted", "reason": "none" }, "value": 12 }]
}
```

| Field | Type | Rule |
|---|---|---|
| `run_id` | string | 32 lowercase hex digits: 16 random bytes, new at each start of the worker and whenever its clock reads before the run's start ([metrics.md](metrics.md#worker-reports)). |
| `started_at` | integer | The run's start, Unix seconds: at least 0, at most the header's `issued_at` + 120. |
| `sequence` | integer | At least 1 and at most 2^53 − 1; counts the reports of one run. |
| `collected_at` | integer | When its totals were read, Unix seconds: from `started_at` to the header's `issued_at` + 120. |
| `samples` | array | At most 512, each a `name`, a `labels` object of strings and an integer `value`, with no other field; no `value` past 2^53 − 1. |

The body says nothing of its node: the coordinator takes it from the signer. A sample the coordinator does not take is dropped and counted, never a reason to refuse the body ([metrics.md](metrics.md#worker-reports)).

## `attempt-result`

```json
{ "job_id": "<64 lowercase hex digits>", "attempt": 1, "outcome": "succeeded", "exit_code": 0 }
```

| Field | Type | Rule |
|---|---|---|
| `job_id`, `attempt` | | Must equal the request path. |
| `outcome` | `succeeded`, `failed`, `canceled`, `refused`, `infrastructure_failure` | `refused` only for an attempt not yet started, including one its node was told to `stop` before it was ever told `started`, which it never ran, and, as a late result, for a lost attempt of an `outcome_unknown` job never told `started` (taken on the node's signed word; [job-queue.md](job-queue.md#late-refusal)); every other outcome only for a running one, or `succeeded`, `failed` or `canceled` as the late result of a lost attempt of an `outcome_unknown` job (`outcome_not_allowed`). |
| `exit_code` | integer | Optional. May be negative; magnitude at most 2^53 − 1. |
| `reason` | token | Optional, free-form for the operator, for example why a job was refused. |

The coordinator stores the whole signed result and returns it with the job, so a client can verify the worker's signature itself. The coordinator's record of the job is advisory, so a client judges the result against the job spec it signed itself: the signer must be a node the spec's payload was sealed to, with a `node.jobs.run` grant and labels covering the spec's class and labels when it signed ([cli.md](../cli.md#jobs)).

## `scheduling-tuning`

```json
{
  "previous_hash": "<base64 content hash of the tuning this one replaces>",
  "settings": { "offer_timeout_seconds": 90, "retry_backoff_seconds": [30, 120], "queued_limit": 40 }
}
```

| Field | Type | Rule |
|---|---|---|
| `previous_hash` | base64 ([canonical](signed-object.md#conventions)), 32 bytes | The content hash of the current tuning, as `GET /scheduling/tuning` returns it. Absent for the first tuning. Another length is `invalid_body`; another hash is `tuning_chain_broken`. |
| `settings` | object | Required, and may be empty. Each member is one of the queue's [tunable values](job-queue.md#tunable-values), by its name there; any other name is `unknown_field`. Each value is an integer, and `retry_backoff_seconds` an array of integers. |

The object replaces the whole tuning: a setting it leaves out goes back to its default. It must be signed by an operator device's identity key and its presence key, since `schedule.tuning.write` has the floor `device` ([grants.md](grants.md#catalog)). Each value it sets must be within the roster's bounds for that setting and within the engine's safety range; the coordinator refuses the object rather than clamp a value. The checks, their order and what happens when a later roster narrows the bounds are in [job-queue.md](job-queue.md#tunable-values).
