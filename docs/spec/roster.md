# Roster document

Status: implemented in `CerebryteProtocol` (`RosterDocument`, `RosterVerifier`), with test vectors in [`spec/vectors/roster.json`](../../spec/vectors/roster.json). Permission evaluation is not yet implemented, and the permission catalogue is not yet defined. How a node persists its current roster and catches up after a restart is not yet specified.

The roster is the JSON body of a signed object of type `roster` ([signed-object.md](signed-object.md#rosters)). Verifiers parse the exact bytes they verified and never re-encode them.

The body must be I-JSON ([RFC 7493](https://www.rfc-editor.org/rfc/rfc7493)): UTF-8 JSON text with no byte-order mark and no unpaired surrogates (`malformed_body`), no object with two members of the same name after escapes are resolved (`duplicate_member_name`), and integers between 0 and 2^53 − 1 (9007199254740991) inclusive (`integer_out_of_range`; enforced on `version`, `epoch` and every `expires`). Verifiers check duplicate names with their own scan of the bytes, because JSON parsers disagree on which duplicate wins.

Two further rules, checked by the same scan: member names are ASCII after escapes are resolved (`non_ascii_member_name`), and every number is written as an integer, with no fraction or exponent, so `1.0` and `1e0` are refused (`non_integer_number`) rather than read as 1.

When a body breaks more than one rule, the verifier reports one reason, by this precedence:

1. The byte scan (encoding, grammar, nesting depth, duplicate or non-ASCII member names, non-integer numbers) reports the first problem in document order.
2. Decoding into the roster model: `malformed_body`.
3. `unknown_field`, then `integer_out_of_range`.
4. Agreement with the header (`header_mismatch`), then the chain (`epoch_regressed`, `version_not_increasing`, `chain_broken`) or, for a first roster, `invalid_genesis`, `anchor_mismatch` and `anchor_not_active`.
5. Structural checks: `unsupported_minimum_suite`; names (`invalid_name`, `duplicate_name`) for the minimum engine version, tiers, roles, identities, release keys and `vault_nodes`; `invalid_vault_node`; roles and their grants; then each identity in document order (names, bindings, console-only permissions, keys); release and recovery keys; and finally liveness (`no_active_vault_node`, then `no_active_console`).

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

Every public key in the roster (identity, presence, release and recovery keys) must be well formed and appear only once.

Every roster must be replaceable: it must leave at least one active vault node in `vault_nodes` (`no_active_vault_node`) and at least one active `console` identity with a presence key (`no_active_console`). Active means `status` is `active` and `expires`, if set, is not before the verification time. This applies to development rosters too, so a development fleet's rosters behave like production ones.

## Tiers, roles and grants

- **Tier:** `name`, `ceremony` (`auto`, `touch`, `template` or `deploy`).
- **Role:** `name`, `builtin` (true only for `operator-admin`, `operator-submit`, `client` and `agent`), `grants`.
- **Grant:** `permission` (a token without `*`), `scope`, `condition` (`none`, `device`, `vault` or `console`). There are no deny rules.
- **Scope:** optional lists `job_classes`, `tiers`, `node_labels`, `repos`, `templates`, `endpoints`, and an optional boolean `own`. An absent list is unrestricted; an empty list is refused. Each entry is an exact value or a prefix pattern ending in a single `*`, never a regular expression. Exact entries in `tiers` must name a tier in the roster.

## Identities

| Field | Type | Rule |
|---|---|---|
| `id` | token | Signer references name identities by this id |
| `kind` | string | `operator-device`, `client-device`, `agent`, `node` or `console` |
| `owner` | token | |
| `identity_key` | key record | Required |
| `presence_key` | key record, optional | Touch ID-gated key |
| `device_class` | token | |
| `labels` | array of tokens | |
| `bindings` | array of `{role, scope?, expires?}` | `role` must exist; `scope` narrows the role |
| `status` | string | `active`, `suspended` or `revoked`; only `active` identities may sign |
| `expires` | integer, optional | Valid through this second |

A **key record** is `{"public_key": base64, "protection": {"mldsa": "hardware" or "software", "ecdsa": "hardware" or "software"}}`: the visible protection record for each half of the composite key.

A role holding a console-only permission may only be bound to an identity of kind `console`. The verifier takes the set of console-only permission names as configuration until the permission catalogue exists.

## Genesis anchor

A production node accepts its first roster against an anchor it learns at enrollment, the only trust it takes from outside the roster chain. The anchor contains:

- the vault node's identity id and its full identity public key;
- the console's identity id and its full presence public key.

The first roster must be signed by exactly those keys (vault node identity signature, console presence signature), must list both identities with those keys, the vault node as a `node` and the console as a `console`, and must name the vault node in `vault_nodes`. Both must be active (`anchor_not_active`). After that, signers come only from the current roster.

The 12-word enrollment fingerprint covers both the vault key and the console presence key. The console presence key reaches the node in an enrollment response signed by the vault key. Enrollment is not yet implemented ([protocol.md](../protocol.md#enrollment)); until it is, the caller builds the anchor.
