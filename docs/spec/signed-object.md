# Signed objects

Status: implemented in `CerebryteProtocol` (protocol version 1.0, suite 1), with test vectors in [`spec/vectors/signed-object.json`](../../spec/vectors/signed-object.json), [`spec/vectors/roster.json`](../../spec/vectors/roster.json), [`spec/vectors/roster-limits.json`](../../spec/vectors/roster-limits.json), [`spec/vectors/roster-chain.json`](../../spec/vectors/roster-chain.json), [`spec/vectors/roster-checkpoint.json`](../../spec/vectors/roster-checkpoint.json), [`spec/vectors/relay-admission.json`](../../spec/vectors/relay-admission.json), [`spec/vectors/gateway-sign-in.json`](../../spec/vectors/gateway-sign-in.json) and [`spec/vectors/model-request.json`](../../spec/vectors/model-request.json).

This is the wire format for every durable signed object: job specs, lease requests, roster changes and the like. It is written so another implementation can produce and verify objects from this page and the vectors alone. Design background is in [protocol.md](../protocol.md).

## Conventions

- Integers are unsigned and big-endian: `u8`, `u16`, `u32`, `u64`. `i64` is two's complement, big-endian.
- `short(x)` is a `u8` byte count followed by the bytes of `x`. `long(x)` is a `u32` byte count followed by the bytes of `x`.
- A **token** is 1 to 255 bytes, each in the printable ASCII range `0x21`–`0x7E` (no spaces, no control characters, no non-ASCII). Identifiers, names and the audience are tokens. Check the raw bytes before any text decoding: a decoder that drops a UTF-8 byte-order mark would otherwise accept one.
- `||` is concatenation. SHA-256 is FIPS 180-4.
- **Base64**, which a signed object's JSON body writes its bytes in (keys, hashes, boxes, objects), is canonical base64 ([RFC 4648 §4](https://www.rfc-editor.org/rfc/rfc4648#section-4)): the standard alphabet, padded with `=` to a multiple of 4 characters, the unused low bits of the last character zero, and no whitespace or line breaks. So the bytes have one spelling, the text they re-encode to. A verifier refuses any other, as it refuses a member that does not decode: `malformed_body` under the [body rules](roster.md) of every signed body, and `invalid_body` for a job spec's `payload`, which the job spec's own rules read ([job-spec.md](job-spec.md#payload)). Among those refused are `AR==` for the byte 1, whose spelling is `AQ==`; `AQ`, unpadded; `AQ===`, with an `=` too many; `AQ==` with a line break; and the URL-safe alphabet's `-` and `_`. A decoder that ignores the unused bits and extra padding, as Foundation's `Data(base64Encoded:)` does, reads `AR==` and `AQ===` as 1, so a verifier also checks that the bytes re-encode to the text. The engine reads the JSON it keeps or carries outside a signed body by the same rule: the [fleet trust file](roster.md#the-fleet-trust-file), the enrollment state a device keeps, and the plaintext of an [enrollment response](enrollment.md#response)'s box.

## Layout

The framing is COSE-shaped (protected header, payload, signatures) so a post-quantum COSE profile can replace it later as a new protocol version.

```
SignedObject =
  long(ProtectedHeader)
  BodyDigest                 32 bytes: SHA-256(Salt || Body)
  long(BodySection)          BodySection = Salt (32 bytes) || Body (0 or more bytes)
  u8 SignatureCount          1 or 2
  Signature[SignatureCount]

Signature =
  SignatureLabel
  long(SignatureBytes)       RFC 10073 MLDSA65-ECDSA-P256-SHA512 signature

SignatureLabel =
  SignerReference
  u8 Role                    1 = identity key, 2 = presence key
```

A body section shorter than the 32-byte salt is malformed.

| COSE_Sign | Here |
|---|---|
| protected | `ProtectedHeader` |
| unprotected | none |
| payload | `BodySection`, with `BodyDigest` carried beside it |
| signatures | `Signature` list; each `SignatureLabel` plays the part of a signature's `kid`, and the protected header lists them all |

`BodyDigest` sits outside the body section so that, once bodies are sealed (the body section becomes ciphertext), a router can still check who signed the header without seeing the body. The salt travels inside the body section, which stops anyone without the body from confirming a guessed body against the digest.

### Protected header

| # | Field | Encoding | Notes |
|---|---|---|---|
| 1 | protocol version, major | `u16` | 1 |
| 2 | protocol version, minor | `u16` | 0 |
| 3 | suite | `u16` | 1 = RFC 10073 MLDSA65-ECDSA-P256-SHA512 |
| 4 | object type | `short(token)` | Also selects the signature context; at most 235 bytes for major version 1 |
| 5 | fleet id | 16 bytes | UUID bytes in RFC 9562 order |
| 6 | unique id | 16 bytes | 128 random bits, fresh per object |
| 7 | issued-at | `i64` | Unix seconds |
| 8 | expiry | `i64` | Unix seconds; must be greater than issued-at |
| 9 | epoch | `u64` | Vault epoch; nodes refuse older ones |
| 10 | roster version | `u64` | The roster the signer's authority comes from (see [Rosters](#rosters)) |
| 11 | signer list | `u8 count` then `SignatureLabel[count]` | Every signature slot, in slot order; see below |
| 12 | audience | `short(token)` | Who the object is for |

The header must be consumed exactly: no trailing bytes inside `long(ProtectedHeader)`.

The signer list has one or two labels. The first has role identity; its signer is **the header signer**, the object's author. A second, if present, has role presence. Any other shape is `malformed`.

### Signer reference

```
SignerReference =
    u8 1  short(token)   roster key: a roster identity's id; Role picks its identity or presence key
  | u8 2  32 bytes       session certificate: SHA-256 of the certificate (reserved; refused today)
  | u8 3                 development key (accepted only by a verifier in development mode)
```

Any other kind byte is malformed.

## Signatures

Every signature covers the same message and context:

```
M   = ProtectedHeader || BodyDigest
ctx = "cerebryte/v" || decimal(major) || "/object/" || objectType     (ASCII, at most 255 bytes)
SignatureBytes = RFC 10073 Sign(sk, M, ctx)
```

For protocol 1.x and object type `job-spec` the context is `cerebryte/v1/object/job-spec`. Because the object type is in the context, a signature over one type never verifies as another. Contexts outside `cerebryte/v<major>/object/` are reserved for signatures that are not signed objects.

Rules for the signature list:

- The labels of the signatures, in order, must equal the header's signer list exactly. Stripping, adding, duplicating, reordering or relabeling a slot is `signer_list_mismatch`. Because the header is signed, every signature commits to the full set of signers.
- The presence signature is by the header signer (the `device` condition). Only roster verification accepts a presence signature by another identity, which must then be a console ([Rosters](#rosters)); everywhere else it is `presence_signer_mismatch`.
- Every signature must verify. An object is never accepted on a subset of its signatures.

A label selects the key a verifier checks the signature with. Signer directories must never hold the same public key twice, including an identity's presence key equal to its identity key, so each label selects exactly one key; roster loading enforces this.

## Identity, replay and hashing

Signatures are malleable (see the design note in [protocol.md](../protocol.md)): a mirrored ECDSA half or recombined halves verify. So signature bytes are never an identifier.

- **Object identity and replay key:** (header signer, unique id).
- **Content hash:** `SHA-256(M)`, that is SHA-256 over the protected header and body digest. Use it for chaining and addressing. It never covers signatures.

## Verification

A verifier holds: its fleet id, the audiences it answers to, the suite floor from its roster, a maximum lifetime per object type (default 86400 seconds), the highest epoch it has seen, a signer directory (its current roster, at some roster version), a replay store and a clock. It verifies in this order and stops at the first failure. Reasons are stable strings, used as metric labels.

**Step 1: structure, floors, signatures**

| Check | Reason |
|---|---|
| Framing parses exactly, with no trailing bytes | `malformed` |
| Protocol version is at least the floor (current or previous minor) | `protocol_version_below_floor` |
| Protocol version is not newer than this verifier's | `unsupported_protocol_version` |
| Rest of the header parses (tokens, signer list shape, expiry after issued-at, no trailing bytes) | `malformed` |
| Signature labels equal the header's signer list, in order | `signer_list_mismatch` |
| Suite is one this verifier implements | `unknown_suite` |
| Suite is at least the roster's minimum | `suite_below_floor` |
| Object type is the one the caller expects | `unexpected_object_type` |
| The presence signer, if any, is the header signer (except under roster verification) | `presence_signer_mismatch` |
| Signer reference is a session certificate | `unsupported_signer_reference` |
| Signer reference is the development key and the directory does not resolve it | `development_signer_not_accepted` |
| Signer, or the key for the role, is in the directory; if not and the header names a newer roster version than the directory's | `roster_stale` |
| ... otherwise | `unknown_signer` |
| Every signature verifies over `M` with `ctx` | `invalid_signature` |
| `SHA-256(Salt || Body)` equals `BodyDigest` | `body_digest_mismatch` |

**Step 2: freshness**

| Check | Reason |
|---|---|
| Fleet id equals the verifier's | `wrong_fleet` |
| Audience is one the verifier answers to | `wrong_audience` |
| Epoch is at least the highest seen | `stale_epoch` |
| `expiry - issuedAt` is at most the maximum lifetime for the object type | `lifetime_too_long` |
| `issuedAt - 120 <= now` | `not_yet_valid` |
| `now <= expiry + 120` | `expired` |
| (signer, unique id) is not in the replay store | `replayed` |
| The replay store answered | `replay_store_unavailable` |

**Step 3: the signer in the verifier's roster**

| Check | Reason |
|---|---|
| Header roster version is not newer than the directory's | `roster_stale` |
| Every signer is active (not suspended or revoked) | `signer_not_active` |
| Every signer's expiry, if any, is not before `now` (valid through that second) | `signer_expired` |

Finally, the verifier commits. It re-reads its clock and refuses the object as `expired` if `now > expiry + 120` (time passes between check and commit), then inserts (header signer, unique id) into the replay store, retained through the whole second `expiry + 120`: the store compares the clock floored to whole seconds, as freshness does, so the record is held for as long as the object can pass the expiry check. A lapsed record is pruned only once it lapsed more than 120 s ago, so a clock stepped back by up to 120 s still finds it and refuses the object as `replayed`. The insert is atomic; if the key is already present (a concurrent copy won), the result is `replayed`. Nothing is recorded for a refused object, so an object refused as `roster_stale` is accepted once the verifier has the newer roster. A caller with further checks of its own (roster verification is one) runs every check, then its own, and commits only if all pass; the Swift API splits this into `check` and `commit`. A checked object can only be committed by the verifier that checked it, so it is recorded in that verifier's replay store under that verifier's policy; anything else is `checked_by_another_verifier`. The maximum lifetime bounds how long any entry stays in the store.

A caller that answers repeats idempotently (the coordinator does, [job-queue.md](job-queue.md#repeats-and-idempotency)) checks an object refused as `replayed` again with every check, except that the replay store must hold it, or the result is `not_recorded` (`checkRepeat` in the Swift API). Every signature, the presence signature included, is verified again, so what the repeat proves is what its own bytes prove. A repeat cannot be committed.

`now` is the verifier's clock floored to whole Unix seconds before any comparison. The tolerance of 120 seconds applies in both directions and the boundaries are inclusive. Arithmetic on header times must not overflow: an implementation saturates or rejects. Grant and permission evaluation follows verification and is specified separately.

An accepted object is marked as accepted under the development key when any signature is by the development key or the signer directory is a roster accepted under the development key. Callers log the mark on every acceptance.

`roster_stale` can be returned before any signature is checked, when the signer or key is missing and the header names a newer roster. Anyone can therefore cause it, and a caller that fetches a roster in response must rate-limit those fetches.

## Rosters

A roster is a signed object of type `roster` whose body is the JSON roster document described in [roster.md](roster.md).

- Body: I-JSON ([RFC 7493](https://www.rfc-editor.org/rfc/rfc7493)), checked on the exact bytes before decoding; see [roster.md](roster.md). When a body breaks more than one rule, the verifier reports the first problem the byte scan meets in document order, and otherwise follows the precedence in [roster.md](roster.md).
- Audience: `fleet`.
- Age: a roster is accepted for its place in the chain, not its age ([roster.md](roster.md#acceptance-and-catch-up)). `expired` is not applied; the expiry only bounds how long the replay record is kept. `not_yet_valid` and replay are applied as usual. Signer expiry (`signer_expired`) and liveness (`no_active_vault_node`, `no_active_console`, `anchor_not_active`) are judged at the roster's `issued_at`, not at `now`.
- Header: the roster version field must equal the version of the current roster, or 0 for the first roster. An older version is `not_based_on_current_roster`; a newer one is `roster_stale` (step 3), so a node is sent the rosters it is missing first. The fleet id and epoch must equal the body's (`header_mismatch`).
- Epoch: never lower than the current roster's (`epoch_regressed`). The highest epoch seen, which every verifier compares objects against, is raised only by rosters accepted here, which are vault-signed, never by other objects.
- Chain: the first roster has version 1 and no `previous_hash` (`invalid_genesis`). Each later roster has a version greater than the current one (`version_not_increasing`), `previous_hash` equal to the current roster object's content hash (`chain_broken`), and an `issued_at` no more than 120 seconds before the current roster's (`issued_before_predecessor`).
- Floors: the roster's `minimum_suite` must be a suite the verifier implements, and its `minimum_engine_version` a SemVer 2.0.0 version no higher than the verifying engine's ([roster.md](roster.md#engine-version)).
- Recording: the roster object is committed to the replay store only after every roster check has passed. A refused roster, for example one with a console signature stripped, never prevents the genuine one from being accepted.

Who must sign depends on the verifier's trust mode, fixed when the verifier is constructed:

| Mode | Required signatures | Result |
|---|---|---|
| Production | The header signer is a vault node named in the current roster's `vault_nodes`, signing with its identity key; the presence signer is a `console` identity in the current roster, signing with its presence key. For the first roster, the signers and keys come from the enrollment anchor instead, and the roster must list both with those keys and name the vault node in `vault_nodes` (`anchor_mismatch`). Anything else is `signers_not_authorized`. | Accepted |
| Development (insecure) | The development key alone, as the identity signature. | Accepted and marked as accepted under the development key, every time |

A production verifier refuses development-key signatures (`development_signer_not_accepted`). A roster accepted in one mode never chains to a roster accepted in the other.

The production signers are declared by the roster itself; the only out-of-band trust is the enrollment anchor for the first roster ([roster.md](roster.md#genesis-anchor)).

Liveness: every roster, the first included, must leave at least one active identity named in `vault_nodes` (`no_active_vault_node`) and at least one active `console` identity with a presence key (`no_active_console`), the signers of the next roster. Active means status `active` and not past its `expires` at the roster's `issued_at`, the time its signers are judged at too ([roster.md](roster.md#acceptance-and-catch-up)). In a first roster, the anchored vault node and console must themselves be active (`anchor_not_active`).

A node re-verifies its stored chain at every start by these rules, without the replay store and without `not_yet_valid` ([roster.md](roster.md#persistence-and-catch-up)).

A roster checkpoint is a signed object of type `roster-checkpoint`, audience `fleet`, at most 900 seconds long, signed by a vault node's identity key alone (or the development key alone): the vault's statement that a roster is current. Its rules and order are in [roster.md](roster.md#checkpoints). Its rejection reasons, after the signed-object reasons above: `trust_mode_mismatch`, `signers_not_authorized`, the body reasons, `invalid_roster_hash`, `roster_not_current` and `roster_mismatch`.

Roster rejection reasons, after the signed-object reasons above: `not_based_on_current_roster`, `signers_not_authorized`, `trust_mode_mismatch`, `genesis_not_anchored`, `anchor_mismatch`, `anchor_not_active`, `malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field`, `integer_out_of_range`, `header_mismatch`, `epoch_regressed`, `invalid_genesis`, `version_not_increasing`, `chain_broken`, `issued_before_predecessor`, `unsupported_minimum_suite`, `invalid_engine_version`, `engine_too_old`, `invalid_name`, `duplicate_name`, `reserved_name`, `unknown_role`, `unknown_tier`, `invalid_pattern`, `empty_scope_list`, `invalid_scope`, `scope_not_allowed`, `condition_not_allowed`, `invalid_builtin_role`, `malformed_key`, `duplicate_key`, `invalid_vault_node`, `console_only_permission_bound_remotely`, `node_only_permission_bound_to_non_node`, `device_only_permission_bound_to_non_device`, `vault_node_serves`, `route_and_serve_shared`, `missing_capacity_caps`, `invalid_capacity_caps`, `invalid_scheduling_bounds`, `invalid_relay`, `invalid_relay_use`, `no_active_vault_node` and `no_active_console`.

## Prekeys

A prekey is a signed object of type `prekey`, audience `fleet`, at most 172 800 seconds long, signed by a `node` identity's identity key alone: the X-Wing public key that boxes are sealed to for that node. A submitter checks it with every check above except replay, since a prekey is read many times, and records nothing. Its rules and rejection reasons are in [sealed-box.md](sealed-box.md#prekeys). A node publishes it to the coordinator, which checks it with every check above, replay included, against the roster it holds ([job-queue.md](job-queue.md#prekeys)).

## Directory requests

A directory request is a signed object of type `directory-request`, audience `coordinator`, at most 120 seconds long, with the body `{}`: an identity holding `roster.read` asking the coordinator for the rosters and the nodes' prekeys before it seals a job ([job-queue.md](job-queue.md#the-directory)). The coordinator checks it with every check above and records it against replay.

## Enrollment objects

Enrollment uses four object types, all signed by the enrollment authority's identity key alone: a vault node's, or the development key. Two are for the device, with audience `enrollment`. A device holds no roster when it checks them, so it checks them against the key its enrollment bundle pins, with every check above except replay, and records nothing.

- `enrollment-prekey`, at most 172 800 seconds long: the X-Wing public key enrollment requests are sealed to, and the approving console. It is never a `prekey`, so nothing seals a job to it.
- `enrollment-response`, at most 3600 seconds long and 4 MiB in size: the authority's answer to an approved request.

Two are for the coordinator that routes enrollment, with audience `coordinator` ([enrollment.md](enrollment.md#routing)):

- `enrollment-token`, at most 600 seconds long, the body `{"token_id": "<uuid>"}`: opens one request slot for a token's public id until it expires.
- `enrollment-pending`, at most 120 seconds long, the body `{}`: asks for the requests waiting. It is recorded against replay.

The coordinator checks all four with every check above against its current roster, records each against replay, and refuses any not signed as a checkpoint is: one identity signature by a vault node of the roster, or the development key under development trust (`signers_not_authorized`).

Their rules and rejection reasons are in [enrollment.md](enrollment.md). The proof of possession an enrollment request carries is a signature outside the signed-object space, with the context `cerebryte/v1/enrollment/proof` ([enrollment.md](enrollment.md#proof-of-possession)).

## Session handshake

A session opens with three object types, each at most 120 seconds long and signed by its signer's identity key alone, with no presence signature (`signers_not_authorized`) ([session.md](session.md#handshake)):

- `session-hello`, audience `coordinator` or, in a routed session, the responder's roster id ([session.md](session.md#routed-sessions)): an initiator's request to open a session with a responder it names. The responder checks it with every check above and records it against replay.
- `session-accept`, audience the initiator's roster id: the responder's answer, bound to the hello by its content hash.
- `session-finish`, audience `coordinator` or, in a routed session, the responder's roster id ([session.md](session.md#routed-sessions)), carried sealed in the session's first frame: the initiator's signature over the transcript.

An accept and a finish are checked with every check above except replay and are never recorded: each opens a context only with a key made for one hello. Their rules and rejection reasons are in [session.md](session.md). The two contexts' `info` strings, `cerebryte/v1/session/r2i` and `cerebryte/v1/session/i2r`, lie outside the signed-object space.

## Clock resets

A `clock-reset`, audience `fleet`, at most 300 seconds long, is the fleet authority's replacement of a node's clock mark left in the future by a clock that ran ahead ([time.md](time.md#reset)). It is signed as a roster is: by a vault node's identity key with a `console` identity's presence key, or by the development key alone under development trust (`signers_not_authorized`). It gets every check above except two: none of its times is compared with the verifier's clock, its signers' standing being judged at its `issued_at`, and nothing is recorded against replay. The node it names judges its times against its raw clock as it applies it, and it applies once because it names the mark it replaces. Its rules and refusals are in [time.md](time.md#reset), its vectors in [`spec/vectors/clock-reset.json`](../../spec/vectors/clock-reset.json).

## Relay admissions

A `relay-admission`, audience `relay:<id>` for the current roster's relay, at most 86 400 seconds long, is the vault's list of the identities the fleet's relay admits ([relay.md](relay.md#admission)). It is signed as a checkpoint is: by a vault node's identity key alone, or by the development key alone under development trust (`signers_not_authorized`). It names the current roster, and its body, at most 1 MiB, is exactly that roster's projection at its `issued_at`. Its rejection reasons, after the signed-object reasons above: `trust_mode_mismatch`, `no_relay`, `roster_not_current`, `signers_not_authorized`, `body_too_large`, the body reasons, `too_many_identities`, `invalid_name`, `duplicate_name`, `identities_not_sorted`, `malformed_key`, `invalid_relay_use`, `roster_mismatch`, `admission_mismatch`, and against the record held, `admission_conflict` and `stale_admission`. Signature bytes are never compared, so a copy with other signature bytes is a repeat of the record held.

## Gateway sign-ins

A `gateway-sign-in`, audience `coordinator`, at most 120 seconds long, with the body `{"service": "model"}`, is a model gateway's first message on the link it dials to the coordinator ([link.md](link.md#the-sign-in)). It is signed by the gateway's identity key, and its signer must be an active node holding `node.model.serve`. The coordinator checks it with every check above against its current roster, `stale_epoch` included, and records it against replay; a copy is refused as `replayed`, never answered as a repeat. Its body is at most 1 KiB, it carries no presence signature, and its signer is not named in `vault_nodes`. Its rejection reasons, after the signed-object reasons above: `signers_not_authorized` for a presence signature, `body_too_large`, the body reasons, `invalid_body` for any service but `model`, `wrong_identity_kind` for a signer that is not a node, `vault_node_serves` for one named in `vault_nodes`, and the grant evaluator's `permission_not_granted` or `binding_expired` for one that does not hold `node.model.serve` now. They are checked in the order [link.md](link.md#the-sign-in) gives.

## Model requests

A `model-request`, audience the model gateway's roster id, at most 120 seconds long, is a device's request to a model gateway, signed by its identity key, with its presence key too if it wishes ([gateway.md](gateway.md#the-model-request)). Its body, `{"route", "body_digest", "max_cost"}`, binds the provider request the start body carries with it by `body_digest`, a digest of its own over a salt of the start body's, distinct from the object's own `BodyDigest`. The gateway checks that digest after step 1 and before step 2, so the body is read only once signed, and a copy sent with another provider request is refused before freshness and replay are checked. Right after the digest, it refuses a start body's salt that is the object's own body section salt, which its journal keeps, or 32 zero bytes, which anyone knows, both as `invalid_body`; the object's own salt has no such rule. Then come steps 2 and 3, and last the signer against the session's peer. An exact copy of a request the gateway recorded is checked again as a repeat and answered with the first copy's outcome, never refused as `replayed` and never started again. Its rejection reasons, beside the signed-object reasons above: `body_too_large`, the body reasons, `invalid_body`, `request_digest_mismatch`, `signer_not_peer` and, against the gateway's reservation, `max_cost_exceeded`.

## Test vectors

[`spec/vectors/signed-object.json`](../../spec/vectors/signed-object.json) holds a `verifier` block (fleet id, audiences, minimum suite, expected object type, maximum lifetime, `now`, highest epoch seen, roster version and signers with base64 public keys and status), an `objects` map from name to base64 object, holding each distinct object once, and a list of cases. Run each case with a fresh replay store, processing its steps in order. Each step names an entry in `objects` and has an `expect` value: `accepted` or a rejection reason from the tables above. Accepted steps also carry the hex `content_hash`.

[`spec/vectors/roster.json`](../../spec/vectors/roster.json) holds a production `verifier` block (fleet id, audiences, `now`, console-only permissions and the genesis anchor with base64 public keys), an `objects` map and cases in the same shape. Its rosters hold only the identities each case needs. A case with its own `genesis_anchor`, in the same shape, is verified against that anchor instead of the verifier block's. The cases come in groups, in this order:

- first, the cases verified against the verifier block's anchor;
- then each group added later, whose cases all carry the group's own anchor.

A case with `trust` `development` is verified under the development key its `development_public_key` gives, rather than against an anchor. A case with an `engine_version` is verified by an engine of that version; one without holds under any version from `0.1.1` up ([roster.md](roster.md#engine-version)), and so do the rosters of every other vector file. A step expecting `engine_too_old` has a `detail` of `minimum_engine_version` and `engine_version`, the versions its refusal names. No two groups share an anchor key or an object. New cases are appended as a new group with fresh keys, so adding them never changes an earlier case or object. Run each case with a fresh replay store, no current roster and a highest epoch seen of 0; each accepted step becomes the current roster and raises the highest epoch seen to its epoch.

[`spec/vectors/roster-limits.json`](../../spec/vectors/roster-limits.json) holds rosters at and over the limit on relay-marked identities ([roster.md](roster.md#relay)), in the shape of `roster.json` and run the same way, with every case under the verifier block's anchor. They are kept apart from `roster.json` because each of their rosters is about 0.8 MB signed.

[`spec/vectors/roster-chain.json`](../../spec/vectors/roster-chain.json) holds the chain cases: catch-up after expiry, signer expiry and liveness judged at `issued_at`, a future-dated roster, a gap, a fork, replay while held and the chain's refusal after retention, mirrored and recombined signatures, and a development catch-up, and a successor dated before its predecessor. Each step carries its own `now`; run each case with a fresh replay store and no current roster, under the verifier block's genesis anchor, the case's own `genesis_anchor` where it has one (as in the roster vectors), or, for cases marked `development`, the development public key.

[`spec/vectors/roster-checkpoint.json`](../../spec/vectors/roster-checkpoint.json) holds a verifier block whose `rosters` are accepted in order to give the current roster, the checkpoint cases, and `staleness` entries: for a held checkpoint (none when absent) and a clock, whether secret-bearing and other work are permitted. A case's `held_issued_at`, where present, is the `issued_at` of the checkpoint a node keeps after its steps.

[`spec/vectors/relay-admission.json`](../../spec/vectors/relay-admission.json) holds the relay admission cases, a development group, a group whose roster changes its relay id and vault nodes, a group of `serve` marks with projections of its own, and the projections ([relay.md](relay.md#admission)).

[`spec/vectors/gateway-sign-in.json`](../../spec/vectors/gateway-sign-in.json) holds the sign-ins a coordinator checks, each case run with a fresh replay store ([link.md](link.md#test-vectors)).

[`spec/vectors/model-request.json`](../../spec/vectors/model-request.json) holds the start bodies a model gateway checks, each case run with a fresh replay store and journal ([gateway.md](gateway.md#test-vectors)).

ML-DSA signing is hedged, so check implementations by verifying the vectors, never by comparing freshly produced signatures. The Swift tests regenerate these files, with new throwaway keys, but leave a file (for the roster file, each group of it) untouched while its cases and settings are unchanged and its objects still verify, so the files change only when the vectors do. Regenerate with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write` (with the test flags in [getting-started.md](../getting-started.md#clone-and-build) if you have only the Command Line Tools). The vectors include the mirrored-ECDSA and recombined-halves cases: each verifies cryptographically and is refused as `replayed` after the original. The prekey and sealed-box vectors are described in [sealed-box.md](sealed-box.md#test-vectors).
