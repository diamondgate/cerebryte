# Roster document

Status: implemented in `CerebryteProtocol` (`RosterDocument`, `RosterVerifier`), with test vectors in [`spec/vectors/roster.json`](../../spec/vectors/roster.json). How grants are evaluated is specified in [grants.md](grants.md); how the coordinator tunes the queue within the scheduling bounds, in [job-queue.md](job-queue.md#tunable-values). How a node persists its current roster and catches up after a restart is not yet specified.

The roster is the JSON body of a signed object of type `roster` ([signed-object.md](signed-object.md#rosters)). Verifiers parse the exact bytes they verified and never re-encode them.

The body must be I-JSON ([RFC 7493](https://www.rfc-editor.org/rfc/rfc7493)): UTF-8 JSON text with no byte-order mark and no unpaired surrogates (`malformed_body`), no object with two members of the same name after escapes are resolved (`duplicate_member_name`), and integers between 0 and 2^53 − 1 (9007199254740991) inclusive (`integer_out_of_range`; enforced on `version`, `epoch`, every `expires`, every capacity cap and every scheduling bound). Verifiers check duplicate names with their own scan of the bytes, because JSON parsers disagree on which duplicate wins.

Two further rules, checked by the same scan: member names are ASCII after escapes are resolved (`non_ascii_member_name`), and every number is written as an integer, with no fraction or exponent, so `1.0` and `1e0` are refused (`non_integer_number`) rather than read as 1.

When a body breaks more than one rule, the verifier reports one reason, by this precedence:

1. The byte scan (encoding, grammar, nesting depth, duplicate or non-ASCII member names, non-integer numbers) reports the first problem in document order.
2. Decoding into the roster model: `malformed_body`.
3. `unknown_field`, then `integer_out_of_range`.
4. Agreement with the header (`header_mismatch`), then the chain (`epoch_regressed`, `version_not_increasing`, `chain_broken`) or, for a first roster, `invalid_genesis`, `anchor_mismatch` and `anchor_not_active`.
5. Structural checks: `unsupported_minimum_suite`; names (`invalid_name`, `duplicate_name`) for the minimum engine version, tiers, roles, identities, release keys and `vault_nodes`; `invalid_vault_node`; roles and their grants (each grant: its permission name, then its scope, then `scope_not_allowed`, then `condition_not_allowed`); then each identity in document order (names and labels; `invalid_capacity_caps` for caps on an identity that is not a node, `missing_capacity_caps`, then `invalid_capacity_caps` for caps out of range; then each binding: `unknown_role`, its scope, `scope_not_allowed`, console-only permissions, node-only permissions; then keys); release and recovery keys; `invalid_scheduling_bounds`; and finally liveness (`no_active_vault_node`, then `no_active_console`). A scope is checked in this order: `empty_scope_list`, `invalid_pattern`, `unknown_tier`, `invalid_scope`.

Checks on the signed object itself, and `not_based_on_current_roster` and `signers_not_authorized`, come before all of these ([signed-object.md](signed-object.md#rosters)). Unknown fields are refused, because an engine that ignored a newer roster's field could apply looser rules than the roster intends. Optional fields are omitted when absent, never `null`.

Binary values (public keys, hashes) are standard base64. Public keys are RFC 10073 MLDSA65-ECDSA-P256-SHA512 encodings (2017 bytes). Times are Unix seconds. Names, ids, labels and permission names are tokens as defined in [signed-object.md](signed-object.md#conventions).

## Top level

| Field | Type | Rule |
|---|---|---|
| `fleet_id` | UUID string | Equals the signed header's fleet id |
| `version` | integer | 1 for the first roster; then strictly increasing |
| `previous_hash` | base64, optional | Content hash of the roster this one replaces; absent only at version 1 |
| `epoch` | integer | Equals the signed header's epoch |
| `minimum_engine_version` | token | Lowest engine version allowed in the fleet |
| `minimum_suite` | integer | Lowest signature suite; must be one the verifier implements |
| `tiers` | array of tier | Unique names |
| `roles` | array of role | Unique names |
| `identities` | array of identity | Unique ids |
| `vault_nodes` | array of tokens | Unique ids of `node` identities (`invalid_vault_node` otherwise). A vault node named here, with a console's presence key, signs the next roster; at least one must be active |
| `release_keys` | array of `{id, public_key}` | Unique ids |
| `recovery_key` | `{public_key}`, optional | Offline recovery signing key |
| `scheduling` | scheduling bounds, optional | The range the console allows for each queue setting ([below](#scheduling-bounds)) |

Every public key in the roster (identity, presence, release and recovery keys) must be well formed and appear only once.

Every roster must be replaceable: it must leave at least one active vault node in `vault_nodes` (`no_active_vault_node`) and at least one active `console` identity with a presence key (`no_active_console`). Active means `status` is `active` and `expires`, if set, is not before the verification time. This applies to development rosters too, so a development fleet's rosters behave like production ones.

## Tiers, roles and grants

- **Tier:** `name` (a token without `*`), `ceremony` (`auto`, `touch`, `template` or `deploy`).
- **Role:** `name` (a token without `*`), `builtin` (true only for `operator-admin`, `operator-submit`, `client`, `agent` and `worker`), `grants`.
- **Grant:** `permission` (a token without `*`), `scope`, `condition` (`none`, `device`, `vault` or `console`). There are no deny rules. A grant of a permission in the [catalogue](grants.md#catalogue) may restrict only that permission's scope dimensions (`scope_not_allowed`); a grant of any other permission loads but never matches. A grant of a node-only permission must have the condition `none` (`condition_not_allowed`): nodes act unattended, so no other condition could be met.
- **Scope:** optional lists `job_classes`, `tiers`, `node_labels`, `repos`, `templates`, `endpoints`, and an optional boolean `own`. An absent list is unrestricted; an empty list is refused. Each entry is an exact value or a prefix pattern ending in a single `*`, never a regular expression. Exact entries in `tiers` must name a tier in the roster. Entries in `repos` must be [repository patterns](grants.md#repository-patterns): a repository name, `*`, or a host or host and owner followed by `/*` (`invalid_pattern`). A `*` that ends a host, owner or name part way is refused, since it also matches look-alike ones. The verifier cannot correct a signed roster, so roster-authoring tooling should suggest the form ending at a `/`, with a warning, before the roster is signed. `own`, when present, must be `true` (`invalid_scope`). How scopes match is specified in [grants.md](grants.md#scopes).

## Identities

| Field | Type | Rule |
|---|---|---|
| `id` | token | Signer references name identities by this id |
| `kind` | string | `operator-device`, `client-device`, `agent`, `node` or `console` |
| `owner` | token | |
| `identity_key` | key record | Required |
| `presence_key` | key record, optional | Touch ID-gated key |
| `device_class` | token | |
| `labels` | array of tokens without `*` | Matched by `node_labels` scopes |
| `bindings` | array of `{role, scope?, expires?}` | `role` must exist; `scope` narrows the role, and may restrict only dimensions that at least one of the role's catalogued permissions has (`scope_not_allowed`). A permission outside the catalogue has none |
| `status` | string | `active`, `suspended` or `revoked`; only `active` identities may sign |
| `expires` | integer, optional | Valid through this second |
| `capacity_caps` | caps | Required on `node` identities (`missing_capacity_caps`), refused on any other (`invalid_capacity_caps`). The most of each resource the coordinator assumes the node has, whatever it reports |

A **key record** is `{"public_key": base64, "protection": {"mldsa": "hardware" or "software", "ecdsa": "hardware" or "software"}}`: the visible protection record for each half of the composite key.

**Caps** are `{"memory_bytes": integer, "cpu_millis": integer, "gpus"?: 0 or 1, "macos_vm_slots"?: 0 to 2}`: absolute values. `memory_bytes` and `cpu_millis` are required (`missing_capacity_caps`); an absent `gpus` or `macos_vm_slots` leaves that dimension uncapped. Caps beyond what any node can have are refused (`invalid_capacity_caps`).

A role holding a console-only permission may only be bound to an identity of kind `console`. The verifier takes the set of console-only permission names as configuration until the catalogue lists the console permissions. A role holding a node-only permission (`node.jobs.run`, `node.heartbeat`, `node.results.report`) may only be bound to an identity of kind `node` (`node_only_permission_bound_to_non_node`).

## Scheduling bounds

The optional top-level `scheduling` object sets, for each queue setting, the range within which an operator may tune it with a `scheduling-tuning` object ([job-spec.md](job-spec.md#scheduling-tuning), [job-queue.md](job-queue.md#tunable-values)). A setting with no bound is not tunable and runs at the engine's default; with no `scheduling` object, nothing is. `min` equal to `max` pins a setting. A bound need not contain the default, which is then clamped into it. The keys are fixed, so a misspelt setting is refused as `unknown_field`.

| Key | Bound |
|---|---|
| `offer_timeout_seconds`, `maximum_claim_wait_seconds`, `sweep_interval_seconds`, `node_suspect_after_seconds`, `node_lost_after_seconds`, `runtime_grace_seconds` | `{"min": integer, "max": integer}` |
| `queued_limit`, `live_attempt_limit`, `waiting_claims_per_node`, `unstarted_offers_per_node`, `abandoned_offers_before_exclusion` | `{"min": integer, "max": integer}` |
| `retry_backoff_seconds` | `{"min": integer, "max": integer, "max_steps": integer}`: the range for each wait, and how many retries may be listed, at most 10 |

Refused as `invalid_scheduling_bounds`: a `min` above its `max`; `max_steps` above 10; and `node_lost_after_seconds.max` not above `node_suspect_after_seconds.min` when both are present, since no valid pair would exist. The engine's own safety ranges still apply after the bounds and win over them, so a bound wider than its safety range, or outside it, is not refused here; values stay within a bound only where it overlaps its safety range. A roster that narrows the bounds below the current tuning, or drops a setting's bound, is accepted: the coordinator clamps the tuned values into the new bounds and logs each change ([job-queue.md](job-queue.md#tunable-values)).

Older engines refuse a roster with a `scheduling` object as `unknown_field`, so raise `minimum_engine_version` when you first add one.

## Genesis anchor

A production node accepts its first roster against an anchor it learns at enrollment, the only trust it takes from outside the roster chain. The anchor contains:

- the vault node's identity id and its full identity public key;
- the console's identity id and its full presence public key.

The first roster must be signed by exactly those keys (vault node identity signature, console presence signature), must list both identities with those keys, the vault node as a `node` and the console as a `console`, and must name the vault node in `vault_nodes`. Both must be active (`anchor_not_active`). After that, signers come only from the current roster.

The 12-word enrollment fingerprint covers both the vault key and the console presence key. The console presence key reaches the node in an enrollment response signed by the vault key. Enrollment is not yet implemented ([protocol.md](../protocol.md#enrollment)); until it is, the caller builds the anchor.
