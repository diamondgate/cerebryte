# Model gateway

Status: the `model-request` object and the start body that carries it are implemented in `CerebryteProtocol` (`ModelRequestObject`, `ModelStart`, `ModelRequestVerifier`), with test vectors in [`spec/vectors/model-request.json`](../../spec/vectors/model-request.json). No gateway exists yet: its operations, its link to the coordinator, its budgets and its usage journal are still to come.

A model gateway is a node of its own that holds a model provider's credential and ends its own sessions. A device reaches a model through it, in a session with it. The gateway holds `node.model.serve`, and a device that may use a route holds `model.invoke` for it ([grants.md](grants.md#catalog)). A model request debits a persisted budget and is journaled, so each one is signed by the device that sends it, as every state-changing or journaled operation is.

## The model request

| Field | Value |
|---|---|
| Object type | `model-request` |
| Audience | The gateway's roster id |
| Signer | The device, with its identity key ([Verification](#verification) says which identities pass). A presence signature by the same identity may follow it, and counts as evidence for a grant's condition; one by another identity is `presence_signer_mismatch`. A roster never resolves the development key, so it is `development_signer_not_accepted` |
| Lifetime | At most 120 seconds |
| Body | Strict I-JSON `{"route", "body_digest", "max_cost"}`, at most 1 KiB (1024 bytes): `body_too_large` otherwise, before anything of it is read |

| Member | Type | Rule |
|---|---|---|
| `route` | string | The route the request names: a token without `*`, so it never reads as a pattern of a `model_routes` grant ([grants.md](grants.md#scopes)) |
| `body_digest` | base64 | `SHA-256(short("cerebryte/v1/model-request/body") \|\| Salt \|\| Body)` over the salt and the provider request of the start body that carries it: 32 bytes, as standard base64 with padding (RFC 4648, section 4), 44 characters, in the canonical form that re-encodes to exactly the characters received |
| `max_cost` | integer | The most the request may cost, in millionths of a USD: 0 to 2^53 − 1 (9007199254740991) |

Every member is required. A member the body does not define is `unknown_field`; `null` in place of a member, a missing member, and a value of another type are `malformed_body`; a number with a fraction or an exponent is `non_integer_number`. A `max_cost` that no 64-bit signed integer holds, such as 2^63, is `malformed_body`, as the engine's strict I-JSON decoding makes it for every signed body; one that fits 64 bits but lies outside 0 to 2^53 − 1 is `invalid_body`. That decoding reads `-0` as 0. A route that is not a token or holds `*`, and a `body_digest` that is not 32 bytes of canonical base64, are `invalid_body` too.

The digest's label is `short` encoded, as every engine label is: the byte `0x1F`, then the 31 ASCII bytes of `cerebryte/v1/model-request/body` ([signed-object.md](signed-object.md#conventions)).

The object conveys what the device asks for, never authority. Once it verifies, the gateway evaluates the signer's `model.invoke` grant with the route as the request's `model_routes` attribute ([grants.md](grants.md#steps)).

## The start body

A start travels only inside a session, as the body of a request of the media type `application/vnd.cerebryte.model-start`:

```
ModelStart =
  long(SignedObject)    the model-request object
  Salt                  32 bytes
  Body                  the rest: the provider's request, forwarded as received
```

- A start body is at most 4 194 304 bytes (4 MiB), a session frame's largest padded plaintext ([session.md](session.md#frames)), so one that came in a frame is never refused for its size. A larger one is `body_too_large`, before anything of it is read.
- A `long` that runs past the end, or fewer than 32 bytes after the object, is `malformed_body`.
- The body is the rest of the start body. A byte added after a start body joins the provider request, so the digest refuses it; a byte added inside the object's `long` makes the object `malformed`.
- The sender draws the salt fresh for each request from a cryptographically secure generator. The gateway keeps the object in its usage journal but not the salt, so the journal cannot confirm a guessed provider request. The object's own body section holds a salt of its own, which the journal does keep, so the gateway refuses a start body whose salt is that one, as `invalid_body`. It refuses a salt of 32 zero bytes as `invalid_body` too, since anyone knows that one; a salt with any nonzero byte passes. Both rules are the start body's salt's: the object's own body section salt is the signed-object framing's, which sets no rule on its value.

## Verification

The gateway verifies a start body received in a session in this order, and stops at the first failure:

1. The start body: its size (`body_too_large`), then its framing (`malformed_body`).
2. Step 1 of the signed-object checks ([signed-object.md](signed-object.md#verification)): structure, floors, the signers and every signature, then `body_digest_mismatch`. The expected object type is `model-request`.
3. The body, as [The model request](#the-model-request) says: its size, strict I-JSON, then its members' rules.
4. The digest: `body_digest` must equal the digest of the salt and the provider request the start body carries (`request_digest_mismatch`). Then the salt must be neither the object's own body section salt nor 32 zero bytes (`invalid_body`).
5. Steps 2 and 3 of the signed-object checks: fleet, audience (the gateway's roster id), epoch, the lifetime of at most 120 seconds, `not_yet_valid`, `expired`, replay, then the signer's standing in the gateway's roster.
6. The header signer is the roster id of the session's peer (`signer_not_peer`). A presence signer is the header signer already.
7. When the gateway commits the request, its reservation against `max_cost` ([The reservation](#the-reservation)), then the replay record, as for any signed object.

The digest follows the signatures, so the body is read only once it is signed. It comes before freshness, the audience among it, and before replay, so a copy of an object sent with another provider request is refused before anything else about the request, including whether it is a repeat, and is never served the first request's stream.

The verifier accepts the request of any identity in the gateway's roster that passes these checks: it does not look at the signer's kind. Only devices make model requests because only they may hold `model.invoke`: the roster refuses that permission bound to anything but an `operator-device` or a `client-device` at load (`device_only_permission_bound_to_non_device`), and the gateway evaluates the signer's `model.invoke` grant for the route once the request has verified ([grants.md](grants.md#steps)). A request a node or a console signs passes this page and is denied there.

The gateway is a verifier with a freshness window of 120 seconds, and applies the clock rules the time spec gives verifiers ([time.md](time.md#two-clocks)): a gateway whose clock it cannot trust refuses every start, and alerts.

### Repeats

A request whose signer and unique id the replay store holds is checked again with every check, except that the replay store must hold it, and then against the session's peer: it is a repeat. A device sends the same start body again when it lost the answer to the first.

- The gateway answers a repeat with the first copy's outcome, or that it is in progress. It never starts it again, and never refuses it as `replayed`.
- A repeat is answered only when it is exact: the gateway recorded its signer and unique id with the same content hash ([signed-object.md](signed-object.md#identity-replay-and-hashing)). Signature bytes are never compared, so a copy with a mirrored ECDSA half is exact. Anything else the replay store holds, such as another object its signer signed with the same unique id, is refused as `replayed`.
- A copy sent in another identity's session is `signer_not_peer`, recorded or not, so no other identity is answered a request's outcome.
- A refused request records nothing, so a copy sent once the refusal's cause has passed is checked as new. A copy that commits just after another copy of it is `replayed`; checked again, it is a repeat.

### The reservation

Before it starts a request, the gateway reserves the most it can cost, in millionths of a USD, from the route's prices and the provider request. A reservation over `max_cost` is refused as `max_cost_exceeded`, with the reservation in the answer; one of exactly `max_cost` passes. The check is made as the request is committed, in the transaction that records it against replay and holds its reservation, so a refused start records nothing. How the reservation is computed is the gateway's own; this page fixes only the comparison.

Since a start refused as `max_cost_exceeded` records nothing, the same start body sent again is checked as new, and may run if the gateway's reservation for it has fallen to `max_cost` meanwhile. It runs once at most, never twice: once it runs, it is recorded, and every later copy is a repeat. A client treats the 409 as the request's terminal outcome and does not send it again; to try again, it signs a new request, with a `max_cost` it accepts.

### Reasons

| Reason | Status | Refused when |
|---|---|---|
| `body_too_large` | 413 | The start body is over 4 MiB, or the object's body over 1 KiB |
| `malformed_body` | 400 | The start body's framing, or the object's body is not strict I-JSON of the request's shape |
| `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field` | 400 | The object's body is not strict I-JSON of the request's shape |
| `invalid_body` | 400 | The route, `max_cost` or `body_digest` breaks its rule, or the start body's salt is the object's own or all zero |
| `request_digest_mismatch` | 400 | `body_digest` is not the digest of the salt and provider request carried |
| `signer_not_peer` | 403 | The header signer is not the session's peer |
| `max_cost_exceeded` | 409 | The reservation is over `max_cost`; the answer names the reservation |

The signed-object reasons keep the statuses roster publication gives them ([job-queue.md](job-queue.md#rosters)): 400 for structure and times, 401 for the signatures, 403 for fleet, audience, epoch and the signer's standing, 409 for `replayed`, and 503 for `roster_stale` and `replay_store_unavailable`.

## Test vectors

[`spec/vectors/model-request.json`](../../spec/vectors/model-request.json) holds a `verifier` block (fleet id, the gateway's id, the default session peer, `now`, the limits, the console-only permissions, a genesis anchor with base64 public keys, and the names of the roster objects to accept in order against it), an `objects` map from name to base64 start body, and a list of cases. Run each case at `now` with a fresh replay store and an empty journal, against the last roster, with its epoch as the highest seen. Each step names a start body and has an `expect` value, checked by a gateway in a session whose peer is the step's `peer`, or the verifier block's when absent:

- A new request is committed with the step's `reservation`, or 0 when absent, then journaled under its signer and unique id with its object's content hash: `accepted`, with the hex `content_hash`.
- A request the replay store holds is `repeat` when the journal holds it with the same content hash, and `replayed` otherwise.
- Anything else is the reason it is refused for.

The cases cover the reasons above, the decided ones first: an accepted request, a wrong digest, a wrong audience, a signer that is not the session's peer, an expired copy, a repeat with another body, and a reservation over `max_cost`. Then come malformed and oversized start bodies, the body's size, members and bounds (`max_cost` of 0, `-0`, 2^53 − 1, 2^53 and 2^63 among them), a `max_cost` altered after signing, a reused salt, an all-zero salt (alone, expired, and with another provider request), a salt with a single nonzero byte, an object under an all-zero body section salt, the lifetime, a presence-signed copy, exact and mirrored repeats, a repeat from another peer, a reused unique id, the check order, and the signed-object reasons the gateway reaches. The oversized start body is 4 194 305 bytes, so the file is about 5.9 MB. Regenerate it with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write`, which leaves it as it is while its cases are unchanged and still verify.
