# Roster document

Status: implemented in `CerebryteProtocol` (`RosterDocument`, `RosterVerifier`, `RosterCheckpointVerifier`), with test vectors in [`spec/vectors/roster.json`](../../spec/vectors/roster.json), [`spec/vectors/roster-limits.json`](../../spec/vectors/roster-limits.json), [`spec/vectors/roster-chain.json`](../../spec/vectors/roster-chain.json) and [`spec/vectors/roster-checkpoint.json`](../../spec/vectors/roster-checkpoint.json). The relay's admission record, the projection of the relay marks, is implemented in `RelayAdmissionVerifier`, with test vectors in [`spec/vectors/relay-admission.json`](../../spec/vectors/relay-admission.json) ([relay.md](relay.md#admission)). The roster chain and its newest checkpoint are stored by `CerebryteStorage` (`RosterStore`); the coordinator stores them, accepts them over its API and delivers them with heartbeat replies ([job-queue.md](job-queue.md#rosters)). Workers store the rosters delivered to them and check job specs and cancels against the newest ([worker.md](worker.md)). How grants are evaluated is specified in [grants.md](grants.md); how the coordinator tunes the queue within the scheduling bounds, in [job-queue.md](job-queue.md#tunable-values).

The roster is the JSON body of a signed object of type `roster` ([signed-object.md](signed-object.md#rosters)). Verifiers parse the exact bytes they verified and never re-encode them.

The body must be I-JSON ([RFC 7493](https://www.rfc-editor.org/rfc/rfc7493)): UTF-8 JSON text with no byte-order mark and no unpaired surrogates (`malformed_body`), no object with two members of the same name after escapes are resolved (`duplicate_member_name`), and integers between 0 and 2^53 − 1 (9007199254740991) inclusive (`integer_out_of_range`; enforced on `version`, `epoch`, every `expires`, every capacity cap and every scheduling bound). Verifiers check duplicate names with their own scan of the bytes, because JSON parsers disagree on which duplicate wins.

Two further rules, checked by the same scan: member names are ASCII after escapes are resolved (`non_ascii_member_name`), and every number is written as an integer, with no fraction or exponent, so `1.0` and `1e0` are refused (`non_integer_number`) rather than read as 1.

When a body breaks more than one rule, the verifier reports one reason, by this precedence:

1. The byte scan (encoding, grammar, nesting depth, duplicate or non-ASCII member names, non-integer numbers) reports the first problem in document order.
2. The minimum engine version, read by itself: `invalid_engine_version`, then `engine_too_old`. A newer roster usually raises the minimum for something older engines do not understand, so this is what they report. It comes before the chain checks, so an implementation that raises an alert for a [fork](#persistence-and-catch-up) raises it for an `invalid_engine_version` or `engine_too_old` roster too, when the chain checks would have shown one. A `minimum_engine_version` that is missing or no string is left to the next step.
3. Decoding into the roster model: `malformed_body`.
4. `unknown_field`, then `integer_out_of_range`.
5. Agreement with the header (`header_mismatch`), then the chain (`epoch_regressed`, `version_not_increasing`, `chain_broken`, `issued_before_predecessor`) or, for a first roster, `invalid_genesis`, `anchor_mismatch` and `anchor_not_active`.
6. Structural checks: `unsupported_minimum_suite`; names (`invalid_name`, `duplicate_name`) for the tiers, roles, identities, release keys and `vault_nodes`, with `reserved_name` after `duplicate_name` for the identities; `invalid_vault_node`; roles and their grants (each grant: its permission name, then its scope, then `scope_not_allowed`, then `condition_not_allowed`); then each identity in document order (names and labels; `invalid_capacity_caps` for caps on an identity that is not a node, `missing_capacity_caps`, then `invalid_capacity_caps` for caps out of range; then each binding: `unknown_role`, its scope, `scope_not_allowed`, console-only permissions, node-only permissions, device-only permissions; then `vault_node_serves`, then `route_and_serve_shared`; then its relay mark, `invalid_relay_use`, which also refuses a mark in a roster with no `relay` record; then keys); `invalid_relay_use` for more than 256 marked identities; release and recovery keys; `invalid_scheduling_bounds`; `invalid_relay`, for the relay record and then for an identity with a relay id of the chain; and finally liveness (`no_active_vault_node`, then `no_active_console`). A scope is checked in this order: `empty_scope_list`, `invalid_pattern`, `unknown_tier`, `invalid_scope`.

Checks on the signed object itself, and `not_based_on_current_roster` and `signers_not_authorized`, come before all of these ([signed-object.md](signed-object.md#rosters)). Unknown fields are refused, because an engine that ignored a newer roster's field could apply looser rules than the roster intends. Optional fields are omitted when absent, never `null`.

Binary values (public keys, hashes) are canonical base64 ([signed-object.md](signed-object.md#conventions)). Public keys are RFC 10073 MLDSA65-ECDSA-P256-SHA512 encodings (2017 bytes). Times are Unix seconds. Names, ids, labels and permission names are tokens as defined in [signed-object.md](signed-object.md#conventions).

## Top level

| Field | Type | Rule |
|---|---|---|
| `fleet_id` | UUID string | Equals the signed header's fleet id |
| `version` | integer | 1 for the first roster; then strictly increasing |
| `previous_hash` | base64, optional | Content hash of the roster this one replaces; absent only at version 1 |
| `epoch` | integer | Equals the signed header's epoch |
| `minimum_engine_version` | SemVer 2.0.0 version, at most 255 bytes | Lowest engine version allowed in the fleet ([below](#engine-version)) |
| `minimum_suite` | integer | Lowest suite, for signatures and [sealed boxes](sealed-box.md#layout) alike; must be one the verifier implements |
| `tiers` | array of tier | Unique names |
| `roles` | array of role | Unique names |
| `identities` | array of identity | Unique ids |
| `vault_nodes` | array of tokens | Unique ids of `node` identities (`invalid_vault_node` otherwise). A vault node named here, with a console's presence key, signs the next roster; at least one must be active |
| `release_keys` | array of `{id, public_key}` | Unique ids |
| `recovery_key` | `{public_key}`, optional | Offline recovery signing key |
| `scheduling` | scheduling bounds, optional | The range the console allows for each queue setting ([below](#scheduling-bounds)) |
| `relay` | relay record, optional | The fleet's relay: its id and origins ([below](#relay)) |

Every public key in the roster (identity, presence, release and recovery keys) must be well formed and appear only once.

Every roster must be replaceable: it must leave at least one active vault node in `vault_nodes` (`no_active_vault_node`) and at least one active `console` identity with a presence key (`no_active_console`). Active means `status` is `active` and `expires`, if set, is not before the roster's `issued_at` ([below](#acceptance-and-catch-up)). This applies to development rosters too, so a development fleet's rosters behave like production ones.

## Engine version

An engine's version and `minimum_engine_version` are [SemVer 2.0.0](https://semver.org/spec/v2.0.0.html) versions: `MAJOR.MINOR.PATCH`, then optionally `-` and a pre-release, then optionally `+` and build metadata, with no leading `v`. The minimum is also a token, so at most 255 bytes. Anything else is refused as `invalid_engine_version`.

A roster whose minimum is above the version of the engine verifying it is refused as `engine_too_old`; the refusal's detail names both versions. "Above" is SemVer precedence (its section 11):

- `MAJOR`, `MINOR` and `PATCH` compare as numbers of any size, in that order.
- A pre-release sorts below its release: `0.2.0-dev` is below `0.2.0`.
- Pre-releases compare identifier by identifier: numeric identifiers as numbers of any size and below any identifier that is not one, the others in ASCII order, and a pre-release that runs out first is the lower.
- Build metadata is ignored: `1.0.0+x` and `1.0.0` are equal.

Every engine component that verifies a roster applies this: the coordinator, the workers, and the CLI and the TUI, to each roster they accept and to each stored one they verify again at start. A client built separately from the engine states the engine version it implements; how it does so is not yet specified. An engine built from a release reports that release; any other build reports the next release with `-dev`, such as `0.2.1-dev`, which is below `0.2.1`. So a roster requiring `0.2.1` is refused by every engine older than that release, development builds included.

A vector case in [`spec/vectors/roster.json`](../../spec/vectors/roster.json) with an `engine_version` is verified by an engine of that version; one without holds under any version from `0.1.1` up. A step there expecting `engine_too_old` has a `detail` with the `minimum_engine_version` and the `engine_version` its refusal names.

## Tiers, roles and grants

- **Tier:** `name` (a token without `*`), `ceremony` (`auto`, `touch`, `template` or `deploy`).
- **Role:** `name` (a token without `*`), `builtin` (true only for `operator-admin`, `operator-submit`, `client`, `agent`, `worker`, `coordinator` and `model-gateway`), `grants`.
- **Grant:** `permission` (a token without `*`), `scope`, `condition` (`none`, `device`, `vault` or `console`). There are no deny rules. A grant of a permission in the [catalog](grants.md#catalog) may restrict only that permission's scope dimensions (`scope_not_allowed`); a grant of any other permission loads but never matches. A grant of a node-only permission must have the condition `none` (`condition_not_allowed`): nodes act unattended, so no other condition could be met.
- **Scope:** optional lists `job_classes`, `tiers`, `node_labels`, `repos`, `templates`, `endpoints`, `model_routes`, and an optional boolean `own`. An absent list is unrestricted; an empty list is refused. Each entry is an exact value or a prefix pattern ending in a single `*`, never a regular expression. Exact entries in `tiers` must name a tier in the roster. Entries in `repos` must be [repository patterns](grants.md#repository-patterns): a repository name, `*`, or a host or host and owner followed by `/*` (`invalid_pattern`). A `*` that ends a host, owner or name part way is refused, since it also matches look-alike ones. The verifier cannot correct a signed roster, so roster-authoring tooling should suggest the form ending at a `/`, with a warning, before the roster is signed. Entries in `model_routes` are route names or a prefix of one followed by `*`, as in every other list: `*` anywhere but at the end is `invalid_pattern`, and an empty list `empty_scope_list`. Only `model.invoke` has the dimension. `own`, when present, must be `true` (`invalid_scope`). How scopes match is specified in [grants.md](grants.md#scopes).

## Identities

| Field | Type | Rule |
|---|---|---|
| `id` | token without `:` | Signer references name identities by this id. An id with `:` is refused (`invalid_name`), since `<kind>:<id>` audiences such as `relay:<id>` keep `:` for themselves. `development_key`, `development-key` and `other` are [reserved](#reserved-ids) (`reserved_name`) |
| `kind` | string | `operator-device`, `client-device`, `agent`, `node` or `console` |
| `owner` | token | |
| `identity_key` | key record | Required |
| `presence_key` | key record, optional | Touch ID-gated key |
| `device_class` | token | |
| `labels` | array of tokens without `*` | Matched by `node_labels` scopes |
| `bindings` | array of `{role, scope?, expires?}` | `role` must exist; `scope` narrows the role, and may restrict only dimensions that at least one of the role's cataloged permissions has (`scope_not_allowed`). A permission outside the catalog has none |
| `status` | string | `active`, `suspended` or `revoked`; only `active` identities may sign |
| `expires` | integer, optional | Valid through this second |
| `capacity_caps` | caps | Required on `node` identities (`missing_capacity_caps`), refused on any other (`invalid_capacity_caps`). The most of each resource the coordinator assumes the node has, whatever it reports |
| `relay` | array of uses, optional | What the identity may use the relay for, by its kind ([below](#relay)) |

A **key record** is `{"public_key": base64, "protection": {"mldsa": "hardware" or "software", "ecdsa": "hardware" or "software"}}`: the visible protection record for each half of the composite key.

**Caps** are `{"memory_bytes": integer, "cpu_millis": integer, "gpus"?: 0 or 1, "macos_vm_slots"?: 0 to 2}`: absolute values. `memory_bytes` and `cpu_millis` are required (`missing_capacity_caps`); an absent `gpus` or `macos_vm_slots` leaves that dimension uncapped. Caps beyond what any node can have are refused (`invalid_capacity_caps`).

A role holding a console-only permission may only be bound to an identity of kind `console`. The verifier takes the set of console-only permission names as configuration; nodes and the coordinator configure it from the [catalog](grants.md#catalog): the permissions whose floor is the `console` condition, none yet. A role holding a node-only permission (`node.jobs.run`, `node.heartbeat`, `node.results.report`, `node.route`, `node.model.serve`) may only be bound to an identity of kind `node` (`node_only_permission_bound_to_non_node`). A role holding a device-only permission (`model.invoke`) may only be bound to an `operator-device` or a `client-device` (`device_only_permission_bound_to_non_device`).

A model gateway is an identity of its own. An identity named in `vault_nodes` may not hold `node.model.serve` (`vault_node_serves`). Under production trust, no identity may hold both `node.route` and `node.model.serve` (`route_and_serve_shared`); under development trust one may, so a development fleet can run both on one identity. Both rules read every binding of the identity, whatever its expiry or its identity's status, so whether a roster passes never depends on when it is checked, and both are checked once the identity's bindings are, before its relay mark.

### Reserved ids

No identity may have the id `development_key`, `development-key` or `other`, each compared byte for byte (`reserved_name`), since each already names something else: `development_key` is the signer the coordinator's development-key acceptance log records for an object the development key signed, while an identity's requests are recorded under its own id; `development-key` is the development key's [seal recipient](enrollment.md#request) label; and `other` is the node id [metrics](metrics.md) give every node past their limit. Only identity ids are narrowed this way: tier and role names, owners, device classes, labels and release key ids keep the token grammar, `:` and these names included. The [enrollment authority](enrollment.md#token) refuses a grant for one of these ids, and for an id with `:`, before it issues a token.

## Scheduling bounds

The optional top-level `scheduling` object sets, for each queue setting, the range within which an operator may tune it with a `scheduling-tuning` object ([job-spec.md](job-spec.md#scheduling-tuning), [job-queue.md](job-queue.md#tunable-values)). A setting with no bound is not tunable and runs at the engine's default; with no `scheduling` object, nothing is. `min` equal to `max` pins a setting. A bound need not contain the default, which is then clamped into it. The keys are fixed, so a misspelled setting is refused as `unknown_field`.

| Key | Bound |
|---|---|
| `offer_timeout_seconds`, `maximum_claim_wait_seconds`, `sweep_interval_seconds`, `node_suspect_after_seconds`, `node_lost_after_seconds`, `runtime_grace_seconds` | `{"min": integer, "max": integer}` |
| `queued_limit`, `live_attempt_limit`, `waiting_claims_per_node`, `unstarted_offers_per_node`, `abandoned_offers_before_exclusion` | `{"min": integer, "max": integer}` |
| `retry_backoff_seconds` | `{"min": integer, "max": integer, "max_steps": integer}`: the range for each wait, and how many retries may be listed, at most 10 |

Refused as `invalid_scheduling_bounds`: a `min` above its `max`; `max_steps` above 10; and `node_lost_after_seconds.max` not above `node_suspect_after_seconds.min` when both are present, since no valid pair would exist. The engine's own safety ranges still apply after the bounds and win over them, so a bound wider than its safety range, or outside it, is not refused here; values stay within a bound only where it overlaps its safety range. A roster that narrows the bounds below the current tuning, or drops a setting's bound, is accepted: the coordinator clamps the tuned values into the new bounds and logs each change ([job-queue.md](job-queue.md#tunable-values)).

Older engines refuse a roster with a `scheduling` object as `unknown_field`, as they do one with a [`relay`](#relay) record or an identity's `relay` mark, so raise `minimum_engine_version` when you first add any of them. An engine that compares the minimum answers `engine_too_old`, not `unknown_field`, for a roster with a member it does not know whose minimum it does not meet, since the minimum is read first ([precedence](#roster-document)).

## Relay

The optional top-level `relay` record names the fleet's relay, and an identity's optional `relay` mark says what that identity may use it for. The record's strings are checked as UTF-8 bytes once JSON escapes are resolved, never as Unicode text.

The record is `{"id": string, "origins": [string]}`, with no other member (`unknown_field`; a missing one is `malformed_body`):

- `id` is 32 lowercase hex digits. It may not be the id of any identity in the roster, the coordinator's included, nor of any identity an earlier roster of the chain listed. The other way round, no identity may have the id of the relay of the roster or of an earlier roster of the chain, even once the relay is gone (`invalid_relay`, checked after the record). `development_key`, `development-key` and `other` are ids with a meaning of their own ([issue #197](https://github.com/diamondgate/cerebryte/issues/197)), and none of them is 32 hex digits, so a relay can never have one.
- `origins` is one to four strings, distinct byte for byte. Each is exactly `https://`, a host and an optional `:` and port, with nothing after it: no path, query, fragment or user information.
- A host is two or more labels joined by `.`, at most 253 bytes, with no trailing dot.
- A label is 1 to 63 of `a`–`z`, `0`–`9` and `-`, and neither starts nor ends with `-`. The last label starts with a letter, so no host reads as an IP address. There are no IP literals of either family, no uppercase and no non-ASCII. An `xn--` label is taken as its bytes and never decoded.
- A port is decimal, 1 to 65535, with no leading zero, and never `443`, so each origin has one spelling.

Anything else is refused as `invalid_relay`, checked after `invalid_scheduling_bounds`.

A mark is an array of `client`, `route`, `push` and `serve`, each at most once, in that order, and never empty. An unknown use is `malformed_body`. Each use is allowed only on some kinds:

| Use | Allowed on |
|---|---|
| `client` | An `operator-device` or a `client-device` |
| `route` | A `node` that `vault_nodes` does not name |
| `push` | Any `node`, a vault node included. A vault node signs push requests and never connects to a relay |
| `serve` | A `node` that `vault_nodes` does not name: a model gateway. The roster does not require it to hold `node.model.serve` |

No use is allowed on a `console` or an `agent`. Anything else is refused as `invalid_relay_use`, checked for each identity in document order, after its bindings.

A superseding enrollment passes the old identity's mark to the new identity and clears it from the old one in the same roster, and refuses a grant that could not hold it under this table ([enrollment.md](enrollment.md#replacement)), so a re-enrolled device keeps its relay access and the count of marked identities does not change.

A mark also needs the roster's own `relay` record. A roster whose identities carry any mark but which has no record is refused as `invalid_relay_use` too, at the first marked identity in document order, whatever an earlier roster of the chain held. A record that is there carries the marks even when it breaks the rules above; it is then refused as `invalid_relay` at its own place, after `invalid_scheduling_bounds`. Without this rule, a mark left behind when the record was removed would stay in the roster unseen, and any record added later, whatever its id, would admit it again. So removing the relay means clearing every mark in the same roster change.

At most 256 identities carry a mark, the most a `relay-admission` record lists ([relay.md](relay.md#admission)). Every marked identity counts, whatever its uses (`serve` alone included, though no record lists it), status or expiry, so whether a roster passes never depends on when it is checked; clearing a revoked identity's mark frees its place. The limit is fixed rather than a setting, because the vault and the relay must agree on it. A roster with more marks is refused as `invalid_relay_use`, checked once every identity and its keys are, before the release keys. For identities with presence keys, labels or bindings, the 1 MiB that `PUT /roster` accepts ([job-queue.md](job-queue.md#rosters)) binds first: about 180 marked identities with presence keys fill it. Either way, a projection always fits within the admission record's limit. [`spec/vectors/roster-limits.json`](../../spec/vectors/roster-limits.json) holds rosters at and over the limit.

The vault tells the relay whom to admit with a signed `relay-admission` record: the id, identity key and mark, without `serve`, of every identity that is marked, active and unexpired ([relay.md](relay.md#admission)). An identity marked `serve` alone is not listed.

A mark is part of the identity's roster entry, which the responder compares for its initiator and the client for its responder, so adding or removing a use ends that identity's sessions as `roster_entry_changed` ([session.md](session.md#roster-changes)). Marking the coordinator `route` therefore ends every client's and worker's session with it, once, and removing the relay ends the sessions of every identity that had a mark, once.

Older engines refuse a roster with a `relay` record or mark as `unknown_field`, so upgrade every engine before publishing one, and raise `minimum_engine_version` to the release that added them ([operations.md](../operations.md#going-back-to-an-older-engine)). In the same way, engines older than the model gateway refuse a `serve` mark as `malformed_body`, a `model_routes` list as `unknown_field` and the built-in `model-gateway` role as `invalid_builtin_role`, and they enforce neither the device-only binding class nor the two gateway rules above: one that meets none of those three accepts a roster granting a model permission, unchecked. So raise `minimum_engine_version` to the release that ships these rules in the first roster that grants a model permission or carries a `serve` mark ([operations.md](../operations.md#going-back-to-an-older-engine)).

## Genesis anchor

A production node accepts its first roster against an anchor it learns at enrollment, the only trust it takes from outside the roster chain. The anchor contains:

- the vault node's identity id and its full identity public key;
- the console's identity id and its full presence public key.

The first roster must be signed by exactly those keys (vault node identity signature, console presence signature), must list both identities with those keys, the vault node as a `node` and the console as a `console`, and must name the vault node in `vault_nodes`. Both must be active (`anchor_not_active`). After that, signers come only from the current roster.

The 12-word enrollment fingerprint covers both the vault key and the console presence key. The console presence key reaches the node in the vault-signed enrollment prekey before approval, and the anchor in an enrollment response signed by the vault key. The node adopts the anchor only after it has caught up the roster chain from version 1 to the roster that response names, and the chain verifies from the anchor ([enrollment.md](enrollment.md#adoption)). Worker nodes and the coordinator enroll today only under development trust, approved by the development tooling's authority with no anchor; no tool approves as a vault node at the console yet.

### The fleet trust file

A node keeps its trust in `fleet-trust.json` in its state directory: the fleet id and either the genesis anchor or, for a development fleet, the development public key. It holds public keys only. It must be owned by the node's user with no group or other permissions and no symbolic links in its path, like the state directory itself, and is at most 64 KiB of strict I-JSON (the rules at the top of this page), its keys in canonical base64 ([signed-object.md](signed-object.md#conventions)). Unknown members are refused.

```json
{"fleet_id": "<uuid>", "mode": "production",
 "genesis_anchor": {"vault_node": "<id>", "vault_node_key": "<base64>",
                    "console": "<id>", "console_presence_key": "<base64>"}}
```

```json
{"fleet_id": "<uuid>", "mode": "development", "development_key": "<base64 public key>"}
```

A worker's enrollment writes it, from the adopted response ([worker.md](worker.md#enrollment)). The coordinator's is written by whoever sets the fleet up: for a development fleet, `cerebryte-dev fleet init` ([getting-started.md](../getting-started.md#run-the-coordinator)). A node never replaces it itself. The coordinator refuses to start without it.

## Acceptance and catch-up

A roster is accepted for its place in the chain, never for its age. How current a node's roster is, is measured separately, by [checkpoints](#checkpoints). So a node that was offline for days accepts every roster it missed, in order, however long ago each expired:

| Check | Applied to a roster |
|---|---|
| Signatures, structure, fleet, audience (`fleet`), `stale_epoch`, `lifetime_too_long` | As for every signed object |
| `not_yet_valid` | Yes: a future-dated roster is refused |
| `expired` | **No.** The expiry only bounds how long its replay record is kept |
| Replay | Yes: a roster presented again is `replayed` while its record is held; after that the chain refuses it (`not_based_on_current_roster`, `version_not_increasing`) |
| Signer standing (`signer_not_active`, `signer_expired`) | Status from the current roster; expiry compared with the new roster's `issued_at` |
| Liveness (`no_active_vault_node`, `no_active_console`) and `anchor_not_active` | Evaluated at the roster's `issued_at` |
| Header, chain, genesis, anchor and every structural check | Unchanged |
| Issued-at | Not more than 120 seconds before the current roster's `issued_at` (`issued_before_predecessor`) |

A node only ever moves forward: the version strictly increases and `previous_hash` must equal the current roster's content hash. Every accepted roster carries the signatures its predecessor demands, a vault node's identity key with a console's presence key, so nobody else can produce a successor. What a coordinator or relay withholding rosters can do is keep a node on an old one; the staleness bounds exist for that.

Rosters arrive one version at a time. A roster whose header names an older roster version than the node holds is `not_based_on_current_roster`; one whose header names a version the node does not hold yet is `roster_stale`, so the missing versions must be sent first. The coordinator answers a roster published ahead of a missing version with HTTP 409 `not_based_on_current_roster`, since the publisher holds the versions it skipped.

**Residual.** Signer expiry is judged at `issued_at`, and a successor may be dated no earlier than 120 seconds before the current roster. So a vault node key used after it expired can still sign a backdated successor until a roster issued more than 120 seconds after that expiry is current; from then on it can sign nothing. It also needs a console presence signature, and a console presence key in an attacker's hands is total compromise under any rule.

## Persistence and catch-up

A node stores every roster it accepts, as its exact signed bytes, in version order, for the life of its state database, beside the replay records. The row and the replay record are written in one transaction, and the node acts on a roster only once it is stored. Stored rows are append-only, so the database refuses to change, delete or replace one, and each must chain on the one before.

At every start, the node re-verifies its stored chain from version 1 against its trust file, by the rules above, except that the replay store is neither consulted nor written (every stored roster is in it) and `not_yet_valid` is not applied (a clock stepped back must not stop the node). Each row's version, content hash, previous hash, epoch and `issued_at` must equal what its bytes say. The highest epoch seen is the newest roster's epoch. A chain that fails stops the node from starting, naming the version and the reason.

| Tampering | Found by | Result |
|---|---|---|
| Any byte of a stored roster | Signature or body digest | Start refused |
| A column that disagrees with its roster | Column check | Start refused |
| A row removed or reordered in the middle | Chain | Start refused |
| Genesis replaced, or the trust file changed after the first roster | Anchor or development key | Start refused |
| Checkpoint bytes | Signature | Checkpoint dropped and an alert raised; the node is then stale |
| The newest rows removed | Not detectable from the chain | The node runs on the older roster. Its checkpoint names the removed roster, so it no longer counts, and the node goes stale within the bounds |

The coordinator delivers rosters with every heartbeat reply, so a node catches up from wherever it stopped:

```mermaid
%%{init: {"sequence": {"diagramMarginX": 160}}}%%
sequenceDiagram
  participant V as Vault
  participant C as Coordinator
  participant N as Node
  V->>C: PUT /roster (console-approved)
  C->>C: verify, store
  V->>C: PUT /roster/checkpoint
  C->>C: verify, store
  N->>C: heartbeat, signed<br/>under the node's version
  C-->>N: newer rosters, oldest first,<br/>and the newest checkpoint
  N->>N: verify each roster, store,<br/>then the checkpoint
```

| Situation | What happens |
|---|---|
| Offline for any length of time | The next heartbeat reply carries every newer roster, whatever its age, then the checkpoint for the newest. The node takes new work again once it holds both |
| The coordinator is behind too | The node is as current as the coordinator; both stay stale until the vault publishes |
| Behind an epoch rise, or no roster yet | The node signs its heartbeat under the epoch it holds (0 with no roster), so it is refused as `stale_epoch`. That refusal comes after the signatures verify, so it carries the rosters too ([job-queue.md](job-queue.md#rosters)); the node adopts them and signs again under the new epoch |
| A version missing from a reply | `roster_stale` for the roster after the gap. The node keeps what it adopted before it and tries again with its next heartbeat |
| Another roster at a version the node holds (a fork) | `version_not_increasing`, `chain_broken`, `invalid_engine_version` or `engine_too_old` for a roster that would be either, or `not_based_on_current_roster` or `replayed` (a reused unique id) when signed by a vault node and a console, with an alert; likewise a vault-signed checkpoint naming it. The node cannot continue on that chain and must be enrolled again |
| The coordinator's store lost | The coordinator starts with no roster (`roster_unavailable`) until the vault publishes again from version 1 |
| The node's own store lost | As a new node: the chain from version 1, against its trust file |

A suspended or revoked node learns so from the refusal of its own heartbeat, which carries the roster that changed it ([job-queue.md](job-queue.md#rosters)).

## Checkpoints

A checkpoint is a signed object of type `roster-checkpoint` saying "at `issued_at`, the vault holds this roster as current". A roster takes a console touch to change; a checkpoint is signed unattended, so the vault can keep every node within the 15-minute bound. A node is as current as the newest checkpoint it holds for its current roster ([permissions.md](../permissions.md#roster-staleness)); a roster is not its own checkpoint.

| Field | Value |
|---|---|
| Object type | `roster-checkpoint` |
| Audience | `fleet` |
| Signer | Production: a vault node named in the current roster's `vault_nodes`, with its identity key and no presence signature. Development: the development key alone |
| Header roster version | The version of the roster it names |
| Header epoch | That roster's epoch |
| Lifetime | At most 900 seconds |
| Body | Strict I-JSON `{"roster_hash": "<base64>"}`: the named roster's content hash, 32 bytes |

A node verifies a checkpoint in this order and stops at the first failure:

1. The node's current roster was accepted under the node's own trust mode (`trust_mode_mismatch`).
2. Every signed-object check, against that roster: signatures, fleet, audience, epoch, lifetime, `not_yet_valid`, `expired`, replay. A checkpoint naming a newer roster version than the node holds is `roster_stale`; the development key under production trust is `development_signer_not_accepted`; a presence signature by another identity is `presence_signer_mismatch`.
3. The signer, as in the table; a presence signature, or any other signer, is `signers_not_authorized`.
4. The body: `malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field`, then `invalid_roster_hash` for a hash that is not 32 bytes.
5. The roster it names: an older version than the node's is `roster_not_current`; the same version with another content hash or epoch is `roster_mismatch`.

A node keeps only the newest checkpoint it holds, by `issued_at`, written in one transaction with its replay record. An older checkpoint for the same roster is accepted but not kept, so freshness never moves backwards. The exact bytes of the checkpoint already held are answered as a repeat even once it has expired, since every heartbeat reply carries it until there is a newer one. The exact bytes of a stored checkpoint the node does not hold, as another writer of its database could leave one, are verified again against the head held, as at start, and held if they name it and supersede the checkpoint held; a stored one naming an older roster is passed over, as at start. Adopting a newer roster leaves the node with no checkpoint until one naming that roster arrives. `roster_mismatch` under a genuine vault signature means two rosters share a version, a fork, and raises an alert.

At start, the stored checkpoint is verified again against the stored head, without the freshness or replay checks. One that fails, or names another roster, is dropped with an alert, and the node is stale until the next.

[`spec/vectors/roster-checkpoint.json`](../../spec/vectors/roster-checkpoint.json) holds the cases, and the staleness bounds at 899, 900 and 901 seconds and at 86 399, 86 400 and 86 401 seconds ([signed-object.md](signed-object.md#test-vectors)).
