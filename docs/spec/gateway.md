# Model gateway

Status: the `model-request` object and the start body that carries it are implemented in `CerebryteProtocol` (`ModelRequestObject`, `ModelStart`, `ModelRequestVerifier`), with test vectors in [`spec/vectors/model-request.json`](../../spec/vectors/model-request.json). The gateway's library, `CerebryteGateway`, and its executable, `cerebryte-gateway` ([operations.md](../operations.md#model-gateway-state)), are built for development fleets only: its identity and enrollment as a node, its roster through its own session with the coordinator, its clock guard, its session table as a routed responder, its routes, the check of a provider request, its client of the provider and its credential, and its operations, described by a document of their own ([Operations](#operations)): the route listing, the start, read and cancel of a model request ([Model requests](#model-requests)), with each identity's starts a minute, the budgets, the settlement of each request and the usage journal, and reading the journal; its metrics of what requests spend, its alerts and its scrape listener; and its link to the coordinator, which carries its sessions to it ([The link](#the-link)).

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
| `quota_exceeded` | 429 | The reservation does not fit a budget ([Budgets](#budgets)); the answer names the budget, `budget`, and the Unix second it resets, `resets_at` |
| `rate_limited` | 429 | The peer started `model_starts_per_minute` requests in the last minute ([Starting](#starting)) |

The signed-object reasons keep the statuses roster publication gives them ([job-queue.md](job-queue.md#rosters)): 400 for structure and times, 401 for the signatures, 403 for fleet, audience, epoch and the signer's standing, 409 for `replayed`, and 503 for `roster_stale` and `replay_store_unavailable`.

## The gateway node

A gateway is a node of its own, enrolled as a worker is ([worker.md](worker.md#enrollment)), from a bundle handed to its service, with its key in its state directory. It runs only under development trust for now: a start refuses a trust file that is not a development fleet's before it opens anything else, and a held roster not accepted under the development key, as `production_trust`; its enrollment refuses production trust the same way, before it pins anything.

A gateway answers sessions only while its standing in the roster it holds is serving: an active node listed with the gateway's own key, holding `node.model.serve` through a live binding, and neither `node.route`, as the coordinator does, nor `node.jobs.run`, as a worker does, under any id but `coordinator`, which a hello's audience would read as the coordinator's own ([session.md](session.md#the-hello)). The holding checks ask whether a live binding reaches the permission, whatever its scope (`GrantEvaluator.holds`). Under development trust a roster may give one identity both `node.route` and `node.model.serve`, which production trust refuses ([roster.md](roster.md#identities)), so the gateway's own check is what keeps it from being the coordinator there.

| Standing | Token |
|---|---|
| Serving | `serving` |
| The id is `coordinator` | `reserved_id` |
| The roster does not list the id | `not_in_roster` |
| Suspended, revoked or past its expiry | `not_active` |
| Listed with another key: the identity's key was rotated | `key_rotated` |
| No live binding to `node.model.serve` | `node_model_serve_not_held` |
| Holds `node.route` | `node_route_held` |
| Holds `node.jobs.run` | `node_jobs_run_held` |

Enrollment pins no identity that is not serving under the roster it adopted: it ends with the standing's token as its reason, removes what it made, and waits for another bundle. A start refuses to run on a stored roster that does not let it serve, with the token as its reason. A running gateway judges its standing again with every roster it adopts, at every hello, before and after its table holds it, at every finish and every request, and at each sweep, so a binding that expires is seen too. While it is not serving it holds no session: every sweep ends any it holds (`roster_entry_changed`), a hello taken while a roster that ends its standing was adopted is refused and its session ended, and a request is answered 503 `session_unavailable`, after which every session ends. Once it leaves serving it logs `gateway_standing_changed` and raises `gateway_not_serving`, once each time, and refuses every hello `session_unavailable` until a roster lets it serve again. A rotated key leaves it not serving for good: it enrolls again, under a new id or with a token that supersedes the old ([enrollment.md](enrollment.md#replacement)). These tokens are log tokens only: none is a reason the gateway answers a request with.

## Roster

The gateway keeps the roster chain from version 1 and the newest checkpoint in its state database, verified again from its trust file at every start, as a worker does. It keeps it current through the signed directory, read inside its own session with the coordinator while its roster is within its bound: the control API's `readDirectory`, sent through the API's generated client, carried by the session client every initiator uses ([session.md](session.md#the-client)), signed with the gateway's key at raw time. Past the bound, the session client first catches up through the directory outside a session, as a worker's does, since it opens no session on a roster past its bound. It reads it once as it starts, before it serves, and then on an interval, `roster_refresh_seconds` (300 s by default); a read that fails keeps the roster it holds, which it serves on while that is within its bound. Each roster and checkpoint is held as soon as it is stored, so the roster the gateway judges by never falls behind the one its database stores: a storage error stops the delivery, logged as `roster_store_unavailable`, and what was stored before it is held, and a roster stored but not held is held, verified again from the database, when the directory delivers it again. Each roster adopted sweeps the session table, then ends every running model request whose peer it no longer grants `model.invoke` for the request's route (`grant_ended`).

The roster is fresh while a checkpoint naming it is within the bound workers apply to work without secrets, 86 400 s, the bound clients hold themselves to ([roster.md](roster.md#checkpoints)). Past it, the gateway opens no session with the coordinator, answers no hello (`session_unavailable`), and lists no route, reads no reply and cancels no request (`roster_stale`). A start spends the provider credential and a budget, so it is held to the bound for secret-bearing work, 900 s, as a worker's work with secrets is: past it, a start is `roster_stale`, while the sessions, the listing, reads and cancels go on.

## Clock

The gateway runs the backwards-clock guard on its own state database, as the coordinator and the worker do ([time.md](time.md#in-the-coordinator-and-the-worker)): built before its roster loads, its mark written at each sweep and as it stops. Guarded time judges every hello, frame, roster and grant; raw time signs its hellos and directory requests. Like the coordinator, it feeds its guard no measure of its clock, and takes a forward step once it has settled. While its state refuses new work, it refuses with 503 and the state's reason, `clock_behind`, `clock_unconfirmed` or `clock_quarantined`, every hello, with `Retry-After`, before anything of it is checked or recorded, and every request in a session, once its frame has opened and the request is charged to its peer's budget, in the coordinator's order ([Refusals](#refusals)). No clock reset is delivered to a gateway yet: one whose clock is behind its mark waits for the clock to pass it.

## Sessions

The gateway answers its sessions as the responder of the model service, so the audience of each hello it accepts and of each finish is its own roster id ([session.md](session.md#routed-sessions)): a hello for the coordinator's audience, or for another node's, is `wrong_audience`. It applies the coordinator's session and rate-limit settings again, by the same names and in the same ranges ([operations.md](../operations.md#gateway-settings)): the pending, idle and age limits, `sessions_per_identity`, the total and pending limits, each identity's handshake and request budgets, and the cap on checks of hellos. A hello through a relay is refused `relay_not_allowed` unless its signer's roster entry is marked `client`, as the coordinator refuses one. Its sessions are held in memory only, so a restart ends them all, and every session ends as it stops (`shutdown`). Each reaches it over its link to the coordinator, which forwards it the session's hello and frames unchanged ([The link](#the-link)).

## The link

Once it serves, the gateway dials its link to the coordinator at the address `--coordinator` names, the one it reads its directory from, as the dialer of [link.md](link.md): over plain HTTP, upgraded at `/gateway/link` with the subprotocol `cerebryte-link.v1`. It holds one link at a time, and a link it dials signs in with a `gateway-sign-in` of its own, signed for it alone, before anything else is sent ([link.md](link.md#the-sign-in)). Nothing about the link needs a path into the gateway's network: the gateway connects out.

However a link ends, the gateway dials again after a wait drawn at random, from one of three tiers ([operations.md](../operations.md#gateway-settings)):

- **Normal**, for what may mend on its own, such as a drop, a `1000` from the coordinator, or a coordinator not reachable: from `link_retry_initial_seconds` up to a bound that starts there and doubles with each dial that fails in turn, up to `link_retry_max_seconds`. The bound starts again only once a link stays signed in for 60 s, so two processes signing in as one identity, which replace each other's link, dial slowly.
- **Slow**, for what only something else can mend, such as a coordinator that does not upgrade the link, a sign-in refused for a clock, or broken framing: from half `link_retry_max_seconds` up to all of it.
- **Stopped**, for a sign-in refused for a reason only a change to the gateway or its configuration mends, such as `wrong_fleet`, `wrong_audience` or a version floor: from half `link_retry_stopped_seconds` up to all of it, with `model_link_sign_in_refused` firing until a sign-in passes. The gateway runs on meanwhile.

A sign-in refused for `stale_epoch`, after the gateway reads its directory again, or for `replayed`, is signed again and sent at once, once, then waits at a tier. One refused for a reason of the gateway's own standing, such as `permission_not_granted` or `signer_not_active`, has it read its directory again: it parks if the roster it then holds no longer lets it serve, and waits at the slow tier otherwise. A parked gateway dials nothing until a roster lets it serve again. The same holds whenever the gateway leaves serving while it holds a link: it tells the coordinator the end of each session it held, then closes the link with `1000`, and parks. Each refusal and close, and the wait that follows, is logged ([operations.md](../operations.md#gateway-log)).

Once signed in, the gateway answers each hello and frame the coordinator forwards through its session table, the same as a session over any other carrier, and keeps the link alive with pings as [link.md](link.md#transport) says. It holds at most `link_exchanges_in_flight` exchanges in flight, from when one is read until its answer is written whole; one that finds every place taken is answered at once 503 `responder_unavailable`, with nothing done, so its initiator may send it again. While it cannot write, as when the coordinator does not read, it goes on reading, and holds only the latest ping to echo. Its answers given at once are bounded too: while 1,024 of them go unwritten, the next hello or frame it would answer at once closes the link with `1008`, and it dials again at the normal tier ([link.md](link.md#limits)).

It tells the coordinator in an `ended` each end of a session it accepted on the link, but only for the reasons that are its own to send: `peer_closed`, `closed`, `frame_rejected` and `frame_limit`, and `idle`, `aged` and `roster_changed`, the last for a changed roster entry or epoch and for leaving serving. An `ended` waits until the answer to every exchange of its session in flight is written. It tells none for a session it ends to make room under `sessions_per_identity`, since `evicted` is the coordinator's, and none as it stops, as it closes the link with `1000`: the coordinator learns of those ends at the session's next frame, which the gateway answers `session_unknown`. Nor does it tell one the coordinator made or makes itself: an end the coordinator sent, one for a link that ended, `link_closed`, or a pending session's at its wait limit, which each side applies ([link.md](link.md#link-drops)). As it leaves serving, the end of a session that waits behind an answer still in flight as the link closes may go untold, which [link.md](link.md#link-drops) bounds.

As a link ends, however it ends, the gateway ends each session that had a hello or frame read on it whose answer was not written whole, `link_closed`, telling no one, and stops the model reads it was answering for them; the model requests themselves run on. Every other session goes on over the next link.

## Routes

The gateway reads its routes from a file it is given, once, at start: strict I-JSON `{"routes": [...]}`, from 1 to 64 routes (`too_many_routes` past them), with no member the format does not define, so a later field is added on purpose, never ignored. Each route is an object of these members:

| Member | Type | Rule |
|---|---|---|
| `name` | string | The name a `model_routes` grant names: a token without `*`, listed once in the file |
| `dialect` | string | The provider request format the route takes: `anthropic-messages` |
| `model` | string | The provider's model id, a token: a request's `model` must be exactly this. It must be the exact id the provider reports in `message_start`, never an alias, since a reply's usage is priced by the model it reports ([Settlement](#settlement)) |
| `max_tokens` | integer | The most output tokens a request may ask for: 1 to 128000 |
| `prices` | object | What the model's tokens cost: `input`, `output`, `cache_write` and `cache_read`, each an integer of millionths of a USD per million tokens, from 0 to 10^9 (1,000 USD per million tokens). Every one is required, so no route runs unpriced |
| `versions` | array of strings | The `anthropic-version` values a request may name: tokens, at least one and at most 32 |
| `betas` | array of strings | The `anthropic-beta` values a request may name: tokens without a comma, since one header carries them all; at most 32, and may be empty |
| `efforts` | array of strings | Optional, none when absent: the `output_config.effort` values a request may name, tokens, each listed once, at most 32, compared byte for byte. A route that lists none takes no request that names an effort, so a request on it runs at the model's default |
| `fallbacks` | boolean | Optional, false when absent: whether a request may ask the provider to answer with another model when the route's model declines (`"fallbacks": "default"` in the request) |
| `fallback_prices` | object | Required with `fallbacks`, and refused without it: an object from each other model id that may answer, a token other than `model`, to its prices, in the shape of `prices`. At least one and at most 32 |

A route without `fallbacks` lists no beta that starts `server-side-fallback-`, in any case, the provider's betas for answering with another model, so no request on it carries one. The gateway cannot know which models the provider may answer with: the file is the operator's statement that `fallback_prices` names every one.

The price bound keeps any reservation the gateway computes from a route within the range of `max_cost`: a 4 MiB request read as two million tokens, at 10^9 per million, is far below 2^53 millionths of a USD.

A file that breaks a rule stops the start, logged with the rule ([operations.md](../operations.md#model-gateway-state)): `invalid_name`, `duplicate_name`, `unknown_dialect`, `invalid_model`, `max_tokens_out_of_range`, `price_out_of_range`, `no_versions`, `invalid_version`, `invalid_beta`, `invalid_effort` (an effort that is not a token, or is listed twice), `fallback_prices_missing`, `fallback_prices_without_fallbacks`, `invalid_fallback_model`, `fallback_beta_without_fallbacks`, or the strict I-JSON reason of a file that is not of the format (`unknown_field` for a member it does not define, `malformed_body` for a member missing or of another type). The file holds no credential and no destination. Every member of a route is listed to each peer that may use it (`listModelRoutes`), so the file is no place for anything a device should not see.

```json
{"routes": [{
  "name": "claude-large",
  "dialect": "anthropic-messages",
  "model": "<provider model id>",
  "max_tokens": 32000,
  "prices": {"input": 5000000, "output": 25000000, "cache_write": 6250000, "cache_read": 500000},
  "versions": ["2026-10-21"],
  "betas": ["server-side-fallback-2026-07-01"],
  "efforts": ["low", "medium", "high"],
  "fallbacks": true,
  "fallback_prices": {
    "<another provider model id>": {"input": 3000000, "output": 15000000, "cache_write": 3750000, "cache_read": 300000}
  }
}]}
```

## The provider request

The provider request a start body carries is checked against its route before anything is sent, and refused unless every part of it is one the route's dialect allows: deny by default. The check reads the request and never changes it: the bytes the gateway sends the provider are exactly the bytes it received, so spacing, escapes, member order and the spelling of numbers all reach the provider as the client wrote them. A request refused is 400 `invalid_body`, with a `detail` naming the first rule it breaks, from the table below; no other reason is answered for it.

The request is scanned once, by the rules of a signed body's bytes ([roster.md](roster.md)): JSON text of one value, valid UTF-8, member names of ASCII only (`non_ascii_member_name`), and nesting at most 64 levels deep. Two more hold for every object in it, at any depth: no member name with a control byte (`control_member_name`), `0x7F` written as itself or any of `0x00` to `0x1F` and `0x7F` written as an escape, such as `\u0000` or `\t`, and no two members whose names are the same ignoring ASCII case (`duplicate_member_name`), so `type` and `Type` are not both in one object. A byte below `0x20` written as itself is `malformed_body` wherever it is, in a member name too, since JSON allows it in no string. Numbers of any form pass, fractions and exponents among them, since they are the provider's to read; anything else is `malformed_body`, as is a request that is not an object. Then come the version and betas the start names, then the members. Every value a rule names is compared byte for byte, with escapes resolved, and never as Unicode text: a string canonically equivalent to the one named but of other bytes, `model-\u212A` for a model `model-K`, say, is not it. The check reads one copy of the request's bytes and builds nothing of what the rules do not read. Every string is checked where it stands, its escapes, its UTF-8 and its control bytes, and is decoded only when a rule reads it and it is short: a member name of at most 255 bytes, or a type or other value a detail may repeat, of at most 64; a longer one is compared where it stands, or not read. A tool's schema or a tool call's input is checked as it is passed over and not held, and of each object's member names only a hash of each is kept while the object is scanned. So checking a request costs the one copy of its bytes, a word for each member name of the object being scanned, and the short strings the rules read: never a copy of a long string.

These rules hold for the whole request, the history it sends back included. A tool call the provider wrote earlier in the conversation, whose `input` has a member name outside ASCII, a control byte, or two names the same ignoring case, makes the request that carries it back refused, and so every later request of that conversation: the conversation cannot go on through the gateway, and a client that wants it to must start another one without that turn. A tool whose input names are ASCII, as tool schemas almost always are, never meets this.

A `detail` that names what it found, a member or a type, is the rule's token, a space and the name, when the name is 1 to 64 bytes of ASCII letters, digits, `_`, `.` and `-` (`[A-Za-z0-9_.-]`), as the provider's block and tool types are: `unsupported_tool web_search_20250305`, say. Any other name, one with any other character, such as a space, a quote, `<`, `*`, a control character or a byte outside ASCII, an empty one, one longer than 64 bytes, or a type that is not a string, is left out, and the detail is the rule's token alone: `unsupported_content`, say. So a client can tell the provider added a block type it does not know, and a detail never carries what a sender chose to put there beyond a short name of those characters.

Every `detail` begins with one of these tokens, the rule's; those marked with a name repeat what they found, by the rule above:

| Detail | Refused when |
|---|---|
| `malformed_body` | The request is not JSON text of one object: its grammar, its UTF-8, a byte below `0x20` written as itself in a string, or nesting past 64 levels |
| `duplicate_member_name` | Two members of one object have names the same ignoring ASCII case |
| `non_ascii_member_name` | A member name has a byte outside ASCII |
| `control_member_name` | A member name has a control byte: `0x7F` written as itself, or any control byte written as an escape |
| `version_not_allowed` | The `anthropic-version` the start names is not one of the route's `versions` |
| `beta_not_allowed` | An `anthropic-beta` the start names is not one of the route's `betas` |
| `unknown_member` | A top-level member the dialect does not allow, with its name |
| `fallbacks_not_allowed` | `fallbacks` on a route without `fallbacks` |
| `missing_member` | A required top-level member is missing, with its name |
| `invalid_member` | A top-level member is not of its form, with its name |
| `model_not_route` | `model` is not the route's |
| `stream_required` | `stream` is not `true` |
| `max_tokens_out_of_range` | `max_tokens` is an integer outside 1 to the route's `max_tokens` |
| `effort_not_allowed` | `output_config.effort` is not one of the route's `efforts`, or the route lists none |
| `invalid_tool` | A tool is not of a client tool's form |
| `unsupported_tool` | A tool has a `type`, so the provider would run it, with the type |
| `invalid_message` | A turn is not of its form |
| `unsupported_content` | A block is of a type not allowed where it is, with the type |
| `invalid_content` | A block of an allowed type is not of its form, with the type |
| `invalid_cache_control` | A `cache_control` is not of its form |

### `anthropic-messages`

| Part | Allowed | Refused as |
|---|---|---|
| `anthropic-version` | One of the route's `versions`, byte for byte | `version_not_allowed` |
| `anthropic-beta` | Each one of the route's `betas`, byte for byte; none is fine. A route without `fallbacks` lists no `server-side-fallback-` beta, in any case ([Routes](#routes)) | `beta_not_allowed` |
| Top-level members | `model`, `max_tokens`, `stream`, `thinking`, `output_config`, `system`, `messages`, `tools`, `tool_choice`, and `fallbacks` on a route with `fallbacks`. `metadata`, `temperature`, `top_p`, `top_k`, `stop_sequences`, `service_tier`, `container`, `mcp_servers`, `context_management` and every other member are refused | `unknown_member <name>`; `fallbacks` on a route without it, `fallbacks_not_allowed` |
| `model` | Required: the route's `model`, byte for byte | `missing_member model`, `model_not_route` |
| `stream` | Required: `true` | `stream_required` |
| `max_tokens` | Required: an integer from 1 to the route's `max_tokens` | `missing_member max_tokens`; a number with a fraction or exponent, or not a number, `invalid_member max_tokens`; any other integer, `max_tokens_out_of_range` |
| `fallbacks` | `"default"` | `invalid_member fallbacks` |
| `thinking` | `{"type": "adaptive"}`, with nothing else: no `display`, which no client sends | `invalid_member thinking` |
| `output_config` | `{"effort": <string>}`, with nothing else, and the effort one of the route's `efforts`, byte for byte: none on a route that lists none. No `format` and no other member | `invalid_member output_config`; an effort the route does not list, `effort_not_allowed` |
| `tool_choice` | `{"type": "auto"}`, with nothing else | `invalid_member tool_choice` |
| `system` | A string, or an array of text blocks | `invalid_member system`, or as a block below |
| `tools` | An array of client tools: each exactly `name` (a string), `description` (a string) and `input_schema` (an object, whose contents are not checked), with `strict` and `eager_input_streaming` (booleans) if it likes. A tool with a `type` is one the provider runs, and is refused, whatever else it holds | `invalid_member tools`; `unsupported_tool <type>`; any other, `invalid_tool` |
| `messages` | Required: an array of turns, each exactly `role`, `user` or `assistant`, and `content`, a string or an array of blocks | `missing_member messages`, `invalid_member messages`; a turn, `invalid_message` |
| A user's blocks | `text` blocks, and `tool_result` blocks: exactly `type`, `tool_use_id` (a string) and `content` (a string, or an array of text blocks), with `is_error` (a boolean) and `cache_control` if it likes. No image, document or any other block | `unsupported_content <type>`; one of an allowed type in another form, `invalid_content text` or `invalid_content tool_result` |
| A text block | Exactly `type` `text` and `text` (a string), with `cache_control` if it likes | `unsupported_content <type>`, `invalid_content text` |
| `cache_control` | `{"type": "ephemeral"}`, with a `ttl` of `"5m"` or `"1h"` if it likes, and nothing else | `invalid_cache_control` |
| An assistant's blocks | The provider's own: `text`, `thinking`, `redacted_thinking` and `tool_use`, and `fallback` on a route with `fallbacks`. Only the block's `type` is checked: every other member it carries is taken as it is | `unsupported_content <type>` |

An assistant turn holds what the provider wrote earlier in the conversation, sent back to it. The provider checks that history against what it wrote, so a block of it the gateway refused for a member it does not know would end the conversation at the provider's next change, and one the gateway rewrote would fail that check. So the gateway checks only that each block is of a type the provider writes and a client may send back; it never reads the rest. A type the provider adds later is refused, by its name, until the gateway allows it.

## The provider

A provider request that passed its check goes to the one destination its dialect has, fixed in the gateway: `https://api.anthropic.com/v1/messages` for `anthropic-messages`. Neither the routes file nor a request can change it. It goes over HTTPS only, under the system's default trust, straight to the provider through no proxy, whatever the system's settings name, through a session that keeps nothing between requests: no cookies, no cache, no credential storage. The session follows no redirect, so a redirect's own answer is the reply, and offers nothing to any authentication challenge but the server's trust, which it leaves to the system's evaluation: every other it cancels, so nothing is sent again for it, with the credential or without it. A 401 that asks for a credential, with `WWW-Authenticate`, by any scheme, still reaches the gateway as the 401 it is: its head is taken from the challenge, and its body is not read.

The request carries the body exactly as received, and only headers the gateway sets. A start carries no header of the client's: of what a client would send the provider, only the version and betas the start names travel, and never an `accept` or an `authorization`. The headers are `x-api-key` (the gateway's credential), `anthropic-version` and, when the start names any, `anthropic-beta`, the betas joined by commas in the order named, and `content-type: application/json`. It carries four headers more, each with a fixed value, so that none says anything of the Mac or its settings: `user-agent: cerebryte-gateway`, `accept: application/json, text/event-stream`, `accept-language: en` and `accept-encoding: identity`, so the reply comes as it is, not compressed. The system adds only the host and the body's length, `cache-control: no-cache`, since the session keeps no cache, and over HTTP/1.1 `connection: keep-alive`, none of which says anything of the Mac. The gateway sends each request once and never retries it: a failure of any kind is the request's end ([The reply](#the-reply)). A request on a kept-alive connection that the provider lets go as the request reaches it, as a stale connection is let go, fails and is not sent again, on that connection or a new one: a test holds this over HTTP/1.1 on the loopback address, and HTTP/2, which the provider may choose, is not tested.

Each request is bounded in time ([operations.md](../operations.md#gateway-settings)): it may take at most `model_request_max_seconds`, 1800 s by default, from when it is sent to its reply's last byte, and may wait at most `model_request_idle_seconds`, 300 s by default, for its next byte, the reply's status first and then each byte of the reply. Past either, the request ends: `upstream_unreachable` when no status had come, and `upstream_cut` once one had, with the bytes that came. The default whole bound gives a reply of 64,000 output tokens about 36 tokens a second. The reply's bytes go into its log as they arrive, and are counted as they arrive: once more than `model_reply_max_bytes` came, the gateway lets the connection go there, whatever has been read of them yet, so no reply holds more than that and its last chunk in memory.

CFNetwork logs what a request carries, its headers among them, when `CFNETWORK_DIAGNOSTICS` is set in the environment, so a gateway started with it set, to any value, is refused `network_diagnostics_on`. Checking a request keeps a hash of each member name, seeded afresh in each run, so a gateway started with `SWIFT_DETERMINISTIC_HASHING` set, to any value, is refused `deterministic_hashing_on`: under a fixed seed a client could choose names whose hashes collide.

The credential is never logged, nor its length or a hash of it, and appears in no error, description or metric. When the provider answers 401, the gateway reads its credential once more ([Credential](#credential)), and the value refused is held refused from then on: the gateway never sends it again while it runs, whatever a later read gives. A value read that has not been refused is used from the next request on; the refused request is not sent again, and the gateway logs `model_credential_changed`. A value that has been refused, the same one or one refused before it, or none, since the credential cannot be read, is not used: every request ends `credential_refused` without reaching the provider, and the gateway raises `model_credential_refused` once for each value refused. Set a new credential and start the gateway again to recover. Either way the request ends `credential_refused`: the provider's 401 never reaches a client as a status, and nothing of its answer is kept.

## Credential

Until the vault holds it, a development gateway keeps its provider credential sealed in its state directory, to a P-256 key-agreement key in this Mac's Secure Enclave. Only standard constructions are used, from CryptoKit. Two files hold it, each mode 0600, owned by the gateway's user and never reached through a symbolic link, under the rules of the node key's file:

- `credential-key`: the Secure Enclave key, `"cerebryte-gateway-credential-key-v1\n"`, the blob's length as a 4-byte big-endian integer, the blob the Secure Enclave gives for the key, the key's public half (X9.63, 65 bytes), and the SHA-256 digest of everything before it. The tag, the length and the digest are checked before the blob reaches the Secure Enclave, and the key it gives back must have the public half recorded beside it. The blob is of no use off this Mac's Secure Enclave.
- `credential.sealed`: `"cerebryte-gateway-credential-v1\n"`, an ephemeral P-256 public key (X9.63, 65 bytes), then AES-256-GCM's 12-byte nonce, the ciphertext, and its 16-byte tag, 4223 bytes in all, whatever the value. The plaintext is always 4098 bytes, so the file says nothing of the value's length: the value's length as a 2-byte big-endian integer, the value, and zero bytes to the end. A file of another size, or whose plaintext has a length out of range or a padding byte that is not zero, is refused. The key is HKDF-SHA256 over the ECDH secret of the ephemeral key and the Secure Enclave key, with salt `short("cerebryte/v1/gateway-credential/salt")` and info `short("cerebryte/v1/gateway-credential/key")`, a `short` label being its byte count as one byte and then its bytes, and 32 bytes of output. The additional data is the tag, the ephemeral public key and the Secure Enclave key's public half, so a file altered in any byte, or sealed to another key, does not open.

The state directory is checked each time either file is reached, as the credential is set, removed or read, the read after a 401 included: beyond the rules of every state directory, no directory above it, from `/`, may be open to the writes of others, its group's or everyone's, unless it is sticky, as `/tmp` is, and each must be owned by root or by the gateway's user, as sshd's `StrictModes` asks, so no other user can move or replace a directory on the way to the files by the directories' modes or owners. Access granted by an ACL is not checked. A start that finds one is refused `credential_unreadable`, and `credential set` and `credential remove` are refused.

The gateway makes its key itself: a start with no `credential.sealed` makes `credential-key` when there is none, and is refused `credential_missing`. `cerebryte-gateway credential set --state-dir <dir>` then turns core dumps off, reads the key's public half from its file, and only then reads one line from standard input and seals it to that key, so it never asks the Secure Enclave for anything, and asks for no value it could not seal: without the key it is refused `no_credential_key` and reads nothing. On a terminal it writes the prompt `Credential: ` to standard error and reads the line a byte at a time with echo off and the terminal's own line handling off, so no byte typed is shown: the erase key takes back a character, back to its first byte, and the kill key the line, and the interrupt, quit, suspend and end-of-file keys end it with nothing set. A line that went past 4096 bytes is refused at its end even when erases brought it back within them. A read from the terminal that gives no byte, at a hangup or on an error, ends the line with nothing set, so a line cut short is never sealed. The terminal is given back as it was however the read ends, a signal from outside included: one whose default action ends the command, `SIGINT`, `SIGQUIT`, `SIGTERM`, `SIGHUP`, `SIGPIPE`, `SIGUSR1`, `SIGUSR2`, `SIGALRM`, `SIGVTALRM`, `SIGPROF`, `SIGXCPU` or `SIGXFSZ`, gives it back, letting go of what was typed and not yet read, and then ends the command as it would have, with nothing set. `SIGTSTP`, `SIGTTIN` or `SIGTTOU` gives it back in the same way and stops the command; continued in the foreground, the command turns echo off again, writes the prompt again, and the line goes on where it was, so nothing typed while it was stopped, or after, is shown or reaches what reads the terminal meanwhile, and the line is sealed whole once it ends. A signal the command was started ignoring stays ignored. `SIGKILL` and `SIGSTOP` cannot be caught, so neither can give the terminal back: after either it stays with echo off until it is reset, with `stty sane` or `reset`. Input that is no terminal, a pipe or a file, is read as it comes, with no prompt, to its first line feed or its end: a last line with no line feed is sealed as it is, so input cut short is sealed cut short, and the provider refuses it, 401, once the gateway next starts and sends with it, which raises `model_credential_refused`. A line that ends with a carriage return, as one written with CRLF does, is refused with an error that says so; the carriage return is never taken off. The value is 1 to 4096 bytes of printable ASCII, `0x21` to `0x7E`, as a header carries it unchanged. The sealed file is written beside the old one and renamed over it, never written in place. `cerebryte-gateway credential remove --state-dir <dir>` removes both files, each only when it is a regular file owned by the gateway's user, never a symbolic link or what one names, whatever its mode, so a file left with the wrong mode can still be removed. A `credential.sealed` found without its `credential-key` can never open, since the key it was sealed to is gone: `credential set` is refused `no_credential_key`, saying to run `credential remove`, start the gateway once so it makes a new key, and set the credential again. A start that finds the files but cannot read them, or whose `credential.sealed` does not open with the key, is refused `credential_unreadable`. The gateway reads the credential as it starts and once more when the provider refuses it ([The provider](#the-provider)): start it again once a new credential is set.

The Secure Enclave key has its default access control, so the sealing does not keep the credential from the gateway's own user: any process running as that user, or as root, that can read `credential-key` and `credential.sealed` can open the credential. What it does keep it from is copies of the files taken off this Mac, in a backup or on a disk taken out, since the key never leaves this Mac's Secure Enclave; the files' owner-only modes keep it from other users.

The value is never logged, nor its length or a hash of it, and is in no error, description or metric. The gateway turns core dumps off first as it starts, before anything is read, the hard limit too (`RLIMIT_CORE` 0 and 0, refused `core_dumps_on` when it cannot), and zeroes the bytes it holds the credential in as it stops. Some copies cannot be zeroed: the header's string, and the request URLSession builds and keeps from it, and any copies CryptoKit makes of the plaintext as it seals and opens it, live in memory the gateway does not own, until that memory is reused.

## The reply

The gateway holds each model request's reply in memory only, in a log of its own, by the peer that sent the request and the request's id: the bytes of the provider's reply in the order they arrived, never parsed or changed; the provider's status and four of its headers, `content-type`, `retry-after`, `x-should-retry` and `request-id`, by their lowercase names, once they are known, and no other header; and the request's end, once it ended. The first end stands. A log holds at most `model_reply_max_bytes` of reply, 32 MiB by default ([operations.md](../operations.md#gateway-settings)): a chunk that would take it past them is not kept, the gateway stops reading the provider, and the end is `reply_too_large`.

A read of a log is at most a given number of bytes from an offset into it, with the head once known, and the end only with the last byte held, so a reader that has the end has every byte. An offset past the bytes held is refused. A read is a function of what the log holds, answered by `readModelStream` ([Model requests](#model-requests)).

The end is an open set: a reader takes a value it does not know as an end all the same.

| End | When |
|---|---|
| `completed` | The provider's reply came to its end, whatever its status |
| `canceled` | The request was stopped before its reply ended |
| `abandoned` | No read began for `model_reply_abandon_seconds` while the request ran, and the gateway stopped it |
| `upstream_unreachable` | No reply came: the provider could not be reached, or the connection failed or ran past a time bound ([The provider](#the-provider)) before a status |
| `upstream_cut` | The provider's connection failed or ran past a time bound after its status, partway through the reply |
| `credential_refused` | The provider refused the gateway's credential ([The provider](#the-provider)). The log holds no status and no byte of the provider's answer |
| `reply_too_large` | The reply grew past `model_reply_max_bytes`, and the gateway cut it |
| `grant_ended` | A roster the gateway adopted, or a binding that expired, ended the peer's grant for the route |
| `shutdown` | The gateway stopped, left serving, or found the request running as it started |

The gateway reaches every one of them.

## Model requests

A model request is started by `startModelRequest`, its reply read by `readModelStream`, and it is stopped by `cancelModelRequest`. Each travels only inside a session with the gateway, for the session's peer, and each rests on the peer's `model.invoke` grant for the request's route, evaluated at guarded time under the roster the gateway holds then. A request is named by its peer and its object's unique id, which the API carries as `request_id`, a lowercase UUID; another identity's request is no request of the peer's. A read or cancel finds a request by the peer's identity and its id alone, in whichever of the peer's sessions it comes, not only the one that started it, so a client that opens a new session goes on reading where it was.

### Starting

The body is a start body ([The start body](#the-start-body)) of the media type `application/vnd.cerebryte.model-start`. The query names the provider request's `anthropic-version`, `version`, and each `anthropic-beta`, `beta`, repeated, in order; no header of the client's is read. The gateway checks a start in this order, and stops at the first refusal:

1. Its roster, within the bound for secret-bearing work, 900 s ([Roster](#roster)): `roster_stale`.
2. The start body and its object ([Verification](#verification), steps 1 to 6).
3. The peer's `model.invoke` grant, with the object's route as the request's `model_routes` attribute and what the object proves as evidence: a presence signature meets a grant's `device` condition. 403 with the evaluator's reason.
4. A repeat ([Repeats](#repeats)) is answered here, 202 with the first copy's id, and never started again, whatever the capacity.
5. The provider request on the object's route ([The provider request](#the-provider-request)), with the version and betas named: 400 `invalid_body`, its `detail` the rule. A route the gateway does not serve is `invalid_body` with the detail `unknown_route`. So a start that can never pass is refused for what it is, whatever the capacity, and never sent again in the belief that it waits for room.
6. The peer's starts a minute, `model_starts_per_minute`, 30 by default ([operations.md](../operations.md#gateway-settings)), checked without spending one: 429 `rate_limited`, before the start takes a place or reaches the database's writes.
7. Capacity ([Capacity](#capacity)): 409 `over_capacity`.
8. The reservation against `max_cost` ([The reservation](#the-reservation)): 409 `max_cost_exceeded`, with `reservation`.
9. The replay record: a copy committed first makes this one `replayed`, and it is checked again as the repeat it is, as below.
10. The budgets ([Budgets](#budgets)): 429 `quota_exceeded`, with `budget` and `resets_at`.
11. The peer's starts a minute again, now spending one: 429 `rate_limited`, which only a start of the same peer committed since step 6 can bring about.

Steps 8 to 11 are the commit, one transaction that also writes the request's row and its journal row ([The usage journal](#the-usage-journal)). Only then is the provider request sent, and the answer is 202 with the request's id. A refusal at any step records nothing: no replay record, no row, no journal row, no place against capacity, and none of the peer's starts, which are spent last, so a start refused for anything else, and a repeat, never spends one. The start is spent inside the transaction, before its commit, and the starts are held in memory, not in the database, so a start whose commit then fails at storage, refused `replay_store_unavailable`, may still count against the rate. A start refused at step 6 or 7 is looked for in the rows first: when a copy of it was committed since it was verified, it is checked again as the repeat it is and answered the copy's id, uncounted; otherwise the refusal stands, with no second verification. The starts are each identity's own, a minute's worth at once, coming back one every 60 / `model_starts_per_minute` seconds, and held in memory only, so a restart makes them whole. The API document names the wait as `Retry-After`, but a response in a session carries none ([session.md](session.md#over-the-api)), so a client refused `rate_limited` backs off on its own, as it does for `over_capacity`. Each refusal is counted in `model_refusals_total` with its reason, and logged `model_start_rate_limited` with the peer and the wait, once a minute for each identity. The grant is evaluated once more as the request is held, under the roster the gateway holds then, with the evidence its start was verified with ([Canceling](#canceling)), and again, under the roster held then, before its provider request is sent, if another was adopted meanwhile: the request is judged under the newest roster the gateway holds at the send, so when that roster no longer grants it, as one that ends the grant or rotates the presence key that signed the start, the request ends `grant_ended`, and one that ends the gateway's standing, or a stop, before the request is held ends it `shutdown`, its provider request never sent. A roster adopted once the request is held ends it as any running request ([Lifetimes](#lifetimes)). The answer is still 202 with its id, and a read gives that end. Two copies of one start body that come together, both checked before either is committed, are both answered the id: the one whose commit finds the other's replay record is checked again, now as the repeat it is.

The gateway's reservation, in millionths of a USD, is `ceil((ceil(bytes / 2) × input + max_tokens × output) / 10^6)`, where `bytes` is the length in bytes of the provider request, the start body's last part, as the gateway sends it; `max_tokens` is the route's; `output` is the dearest `output` price and `input` the dearest input price, each in millionths of a USD per million tokens, of the route's `prices` and, on a route with `fallbacks`, every one of its `fallback_prices`; and an input price is the dearest of `input`, `cache_write` and `cache_read`, since a request may write its whole input to the cache. So the request's bytes, halved and rounded up, are taken as its input tokens.

### Reading

A read names an `offset` into the reply, the bytes the client has, and a `wait` from 0 to 25 seconds, 0 when absent. Any offset from 0 up to the bytes the gateway holds may be read, again and again, until the reply is let go ([Lifetimes](#lifetimes)). A read answers once there are bytes past the offset, or the end, or after `wait` seconds with none, but never sooner than 250 ms after the last answer for the same request: one that comes sooner is held until then, never refused, and with a `wait` it answers on the first byte past the offset after that. It gives at most 262 144 bytes (256 KiB) from the offset, as standard base64, with the provider's status and headers once they came (`upstream`), and the request's end only with the last byte ([The reply](#the-reply)): `end` is `{"state","length"}`, `length` the reply's total byte count. An offset past the bytes held, or a `wait` out of its range, is 400 `invalid_query`.

Reads of one request in flight together take turns, in the order they came, each answer 250 ms at least after the one before. A read waits for its turn until the later of its own `wait` and 250 ms after the last answer as it came, so a read with none ahead of it always has its turn; one whose turn has not come by then answers with no bytes and no end, so it never waits on those ahead of it for longer. A read the gateway answers once the reply is let go is not held.

A read that waits holds its session until it answers, and a session carries one request at a time ([session.md](session.md#turns)), so a client opens a session for each read that waits, and one more, a control session, for its starts and cancels, so that neither waits behind a read.

Once the gateway lets the reply go, a read at any offset gives the request's end alone, with no bytes and no `upstream`, from its row. Re-reading after a read gave the end is best-effort: while the reply is kept ([Capacity](#capacity)) a read gives the same bytes and end again, and after it the end alone. A client judges what it has by `length`: when its offset equals `length`, it has the whole reply; when it is given the end alone at a lower offset, the bytes between were let go and it has lost them. `length` is left out, never given as 0, when the gateway does not know it, as for a request a restart ended (`shutdown`, [Lifetimes](#lifetimes)): the client then takes the reply as cut.

### Canceling

A cancel stops the provider request and ends the request `canceled`, unless it had ended, and lets go of its reply at once, freeing its place against capacity ([Capacity](#capacity)): a read then gives the end and the length alone, from its row, whether that end is `canceled` or one the request had before. It is answered 204 however often it is sent, also once the request has ended. It is not signed: it can only lower what the provider bills, as not reading it does. Against the budgets, though, a request canceled once its provider request was handed to the transport counts at its reservation ([Settlement](#settlement)), since the gateway cannot know what the provider generated before it stopped.

A read or cancel of an id that is not one of the peer's requests, unknown or another identity's, is 404 `not_found`. Either is 403 with the evaluator's reason once the peer's grant no longer covers the request's route. The request is evaluated again with the evidence its start was verified with, which a session cannot carry, under the roster the gateway holds then: a presence signature its start carried meets a grant's `device` condition only while that roster holds the same presence key for the peer, the one that made the signature, and that key's protection proves a touch, and any grant that covers the route and whose condition is met allows it. Past the roster's bound for other work, 86 400 s, either is 503 `roster_stale`.

The credit is tied to the presence key that signed the start, recorded as its SHA-256 digest, so rotating that key revokes it: a roster that lists another presence key for the peer, even one held in hardware, ends every running request the old key started `grant_ended` as it is adopted ([Lifetimes](#lifetimes)), and refuses their reads and cancels `presence_required`, as it does a roster that removes the key. A planned rotation ends them the same way, so rotate a presence key between requests, or expect its running requests to end; a request signed with the new key starts as before.

### Capacity

A request holds a place against capacity while it runs and, once it ended, until a read gives its end: the read whose answer holds the last bytes and the end, not one at an earlier offset. A cancel frees the place at once, and so does letting the reply go ([Lifetimes](#lifetimes)); a cancel and a read that gives the end at the same time free it once. The gateway holds at most `model_streams_per_identity` places for each identity at once, 2 by default, and at most `model_streams_total` in all, 8 by default ([operations.md](../operations.md#gateway-settings)). So a client that reads each reply to its end, a turn and then its title, say, may start the next at once. A start past either is 409 `over_capacity`, as the coordinator answers a node over its capacity ([job-queue.md](job-queue.md#what-the-coordinator-checks)), counted in `model_refusals_total` with no identity. It names no wait, since a response in a session carries no `Retry-After` ([session.md](session.md#over-the-api)): the client backs off on its own. The refusal records nothing, so the client may send the same start body again, backing off, until its object expires, and then signs a new one. While the gateway is not serving, a start is 503 `session_unavailable`.

A reply whose end a read gave no longer holds a place, but is kept for a read again until its retention passes ([Lifetimes](#lifetimes)), within `model_retained_bytes` for every identity's together, 64 MiB by default and never less than `model_reply_max_bytes`, so any one reply can be kept. Each kept reply counts its bytes, and at least 1 KiB. A reply kept past that bound lets the gateway go of others first from the identity whose kept replies count the most, the first it kept first within it, so one identity reading many replies never lets go of another's. A reply let go so looks to a read as any reply let go: the end and the length alone, from its row. Each is counted in `model_replies_evicted_total`, with no identity, and logged `model_reply_evicted`, so a bound set too small shows. The gateway's memory for replies is so bounded by `model_streams_total` × `model_reply_max_bytes` for the replies that hold a place, and `model_retained_bytes` for those kept.

### Lifetimes

A running request no read began for in `model_reply_abandon_seconds`, 30 s by default and never less, ends `abandoned`, its provider request stopped and its reply let go at once. A request that ended, whatever its end and whether or not a read gave it, keeps its reply for `model_reply_retention_seconds` after it ended, 120 s by default and never less, read or not, and then the gateway lets it go, at the next sweep, also while a read of it is in flight. Ending a reply sooner for not being read is never done: an ended reply nobody read is kept as long as one read to its end. A cancel lets go of a reply at once, and `model_retained_bytes` may let go of one read to its end sooner ([Capacity](#capacity)). A running request ends within `model_request_max_seconds` of being sent ([The provider](#the-provider)), so no request holds a place longer than that and the retention together, to the next sweep, and one read to its end holds none from then. A client that reads a request at least every 30 seconds keeps it, and has two minutes from its end to read the end. Each sweep, and each roster the gateway adopts, also ends every running request whose peer's grant no longer covers its route, `grant_ended`, so a binding that expires ends what it allowed at the next sweep, and a roster that rotates the presence key a request's start was signed with ends that request as it is adopted ([Canceling](#canceling)).

A roster that ends the gateway's standing ends every running request `shutdown`, logged `model_requests_ended` with the reason `standing_ended`, and no start is taken until the gateway serves again. A gateway that stops ends them `shutdown` too, logged with the reason `stopped`, and one that starts ends every request its last run left running as `shutdown`, logged the same way: a reply is held in memory only, so it went with that run, and its length was never recorded, so a read gives none.

An end the database cannot record is logged `model_request_end_unrecorded`, once, and recorded again at each sweep until it is; meanwhile a read is given that end and its length, also once the reply is let go, so a client never waits on a row that still says it runs. A gateway that stops before it is recorded ends the request `shutdown` as it starts again, with no length.

### Rows

The gateway keeps a row for each request it committed in its state database ([operations.md](../operations.md#model-gateway-state)): its signer and unique id, its object's content hash, its route, the SHA-256 digest of the presence key whose signature came with it, if one did, its reservation, when it started, `running` or its end once it ended, one of the ends of [The reply](#the-reply) and nothing else, and once it ended its reply's total byte count, `reply_length`, null when that is not known, as for a request a restart ended, and never 0 for unknown. No row holds a salt or any byte of the provider request or its reply. Each request also has a journal row, kept longer ([The usage journal](#the-usage-journal)). A repeat is answered from it, and so is a read once the reply was let go. Each commit lets go of up to 256 rows that ended more than `model_request_retention_seconds` before, 86 400 s by default, by when they ended, so a request that runs longer than that keeps its row. The setting is never less than 360 s, the longest a request's replay record is held after its commit, the object's lifetime of at most 120 seconds and the clock tolerance of 120 seconds before its issue and after its expiry, plus `clock_backwards_limit_seconds`, 5 s by default, the most the system clock may be behind the gateway's guarded time while it still takes work ([time.md](time.md#two-clocks)): 365 s by default. So a row lives as long as a copy of its object could still be a repeat, and a request is never started twice.

### Budgets

A start's reservation must fit three budgets, each in whole USD ([operations.md](../operations.md#gateway-settings)): what its peer's requests may be charged in the UTC day, `model_budget_device_daily_usd`, 10 by default; in the UTC month, `model_budget_device_monthly_usd`, 100 by default; and what every request of the gateway may be charged in the UTC month, `model_budget_fleet_monthly_usd`, 300 by default. Each may be `unlimited`, and none may be 0: to stop a device spending, end its grant. Two gateways each count only their own requests.

A request counts in the UTC day and month of guarded time as it is committed, fixed then: settling it later never moves it, and a clock set back never takes a start into a day already past. Every request of the period counts, one still running at its reservation and one settled at what it was charged ([Settlement](#settlement)). A start fits a budget when what the period's requests count, with its own reservation, is at most the limit, so one that fills it exactly passes. The check is made in the transaction that commits the request, so starts made together are each counted with the others, and never spend past a budget between them.

A start that does not fit is 429 `quota_exceeded`, with `budget`, `device_day`, `device_month` or `fleet_month`, and `resets_at`, the Unix second the budget's period ends. Of several budgets it does not fit, it names the one that resets last: the device's month before the gateway's, and either before the day. It records nothing and spends none of the peer's starts. Waiting seconds does not help, so it names no `Retry-After`: the client waits for `resets_at`, or asks for less, with a shorter provider request or a route with a lower `max_tokens`. Each refusal is counted in `model_refusals_total` with its reason and in `model_budget_refusals_total` with its budget, and logged: `model_device_budget_reached` for a device's budget, with the peer, the budget, its limit and `resets_at`, once a minute for each identity and budget, and `model_budget_reached`, a warning, for the gateway's, once a minute, whenever the start does not fit it, though the refusal names the device's month. The first such refusal of each month raises `model_fleet_budget_reached`, and a sweep that finds the gateway's month counting `model_fleet_budget_alert_percent` of its budget or more, 80 by default, raises `model_fleet_budget_threshold`, once a month, so the operator hears before every device is refused ([operations.md](../operations.md#gateway-metrics)).

### Settlement

Each request is settled once, as its end is recorded and in the same transaction, by the first end it had, and is never charged more than its reservation.

| End | Charged |
|---|---|
| `completed` with a 2xx status, its usage read and priced | Its usage |
| `completed` with a 2xx status, its usage unknown, or on a model the route gives no price | The reservation |
| Any end once a reply's head with a status other than 2xx was recorded: `completed`, `upstream_cut`, `reply_too_large`, `canceled`, `abandoned`, `grant_ended` or `shutdown` | Nothing |
| `credential_refused` | Nothing |
| Any end before the provider request was handed to the transport, such as `grant_ended` or `shutdown` before the send | Nothing |
| `upstream_unreachable` with no byte of the provider request sent | Nothing |
| `canceled` once the provider request was handed to the transport, while its connection is still being made, though the transport then finds no byte of it was sent | The reservation |
| `canceled`, `abandoned`, `upstream_cut`, `reply_too_large`, `grant_ended` and `shutdown` once it was handed over, with no head or a 2xx one, and `upstream_unreachable` once it may have reached the provider | The reservation |
| Found running as the gateway starts again | The reservation |

A provider that answers with an error status generates nothing it bills, so such a reply is charged nothing however it ends. A request ended while its connection is being made is charged its reservation: its end is fixed first, while it might have been sent, and is not lowered by what the transport finds after. So a cancel can only lower what the provider bills. Against the budgets, though, it counts at the reservation.

The transport takes a provider request as never sent only when the task's metrics show that no byte of its head or body went out, as when its connection could not be made or its TLS failed. Otherwise it may have reached the provider, and is charged its reservation.

The usage is read from the reply as it arrives, never held whole, and never changes what a read gives. On an `anthropic-messages` route it is read from the `message_start` event and each `message_delta`, each held to 64 KiB however the reply's bytes are split, the last counts standing, and it is known only once `message_stop` came and the reply ended with no event partway through. With fallbacks, a `message_delta` lists every attempt in `usage.iterations`, at most 64, each with all four of its counts, declined ones too, and the latest `message_delta` with a usage stands, so one that lists none prices its totals on `message_start`'s model; and each attempt is priced at its own model's prices: the route's `prices` for the route's model, `fallback_prices` for another. Its cost, in millionths of a USD and rounded up, is `ceil((input_tokens × input + output_tokens × output + cache_creation_input_tokens × cache_write + cache_read_input_tokens × cache_read) / 10^6)` over every attempt. An `error` event, an event past its bound or not of its form, a count outside 0 to 2^53 − 1, and a reply with no `message_start` leave the usage unknown. An attempt on a model the route gives no price is logged `model_usage_unpriced`, a warning, with the model when it is a token, so the routes file can be put right: when it is the route's own model under another id, as when the route names an alias, set the route's `model` to the id the provider reports; when it is a model the provider fell back to, add it to the route's `fallback_prices`, which never names the route's own model. The provider bills a cache write by how long it is kept, so set a route's `cache_write` to the dearest that the requests it takes may write.

Each settlement is logged `model_request_settled`, with the peer, the request id, its basis, `usage`, `reservation` or `none`, and the millionths of a USD charged, and counted by its basis, with what it charged, what it let go of the reservation and the tokens journaled, never by identity, route or model ([operations.md](../operations.md#gateway-metrics)). The first unpriced reply of each model raises `model_unpriced_model`, for at most 64 models a run.

### The usage journal

The gateway journals each request it commits in its state database ([operations.md](../operations.md#model-gateway-state)), in the transaction that commits it: its signer and unique id; its route; its signed object, which holds the digest of the provider request, never its bytes; when it started; the UTC day and month it counts in; its reservation; and once it is settled, how, `usage`, `reservation` or `none`, what it was charged, when, and, for a usage the provider reported, the model that answered and the tokens of every attempt together. It is `reserved`, at its reservation, until then. No journal row holds the start body's salt or any byte of the provider request or its reply.

Each budget's sum is read from an index of its own, by signer and day for a device's budgets and by month for the gateway's, which holds the settlement, the reservation and the charge, so no sum reads a row or its object, and a sum whose budgets are all `unlimited` is not read at all.

The journal keeps `model_usage_retention_months` months, 13 by default and never fewer than 2, the current month counted ([data-lifecycle.md](../data-lifecycle.md)). Each sweep lets go of up to 256 rows of earlier months, never one still `reserved`, and logs `model_usage_pruned` with the count. A request committed before the journal was added is in none. The months are guarded time's ([time.md](time.md)), which keeps the highest time the clock has shown, so the retention is counted in months begun, not in time elapsed: a clock that steps forward across the ends of k months, and is adopted, makes the sweep take each as begun, so it lets go of the k earliest months kept k months early; a step of the whole retention or more lets go of every month before the one it lands in, the month that was current before the step among them, all but its running requests. A correction back does not bring them back. The budgets count by the same guarded months, so what is lost is the history alone: a budget's period is the one the step lands in either way.

### Reading the journal

`getModelUsage` reads the journal's totals, for one identity's requests or for every request of the gateway, from one UTC day to another: `from` no later than `to`, spanning at most 400 days, both counted. A query without `from` reads from the first day of the current UTC month and one without `to` to the current day, both by guarded time, and one without `scope` is `identity`. The window is read from `retained_from` at the earliest, the first day of the earliest month the journal keeps by guarded time, so a row a sweep has yet to let go of is never read; its last day is as asked. The answer holds:

- `days`: each day of the window with a request, in order, with `requests`, the requests that count in it, running or settled; `charged`, what those settled were charged; and `running`, what those still running reserve.
- `months`: the same for each month the window touches, whole, so a window that starts or ends mid-month still gives the month's totals.
- `budgets`: each budget of the scope as it stands now, the one a start is checked against: `device_day` and `device_month` of the identity, or `fleet_month`, each with `limit`, absent when it is `unlimited`; `charged`, every settled request of its period at its charge and every running one at its reservation; and `resets_at`.

Amounts are in millionths of a USD. A day's or a month's sums are read from an index of their own, by signer and day for an identity's and by day (gateway migration 4) or month for the gateway's, so no sum reads a row or its object. The reads are made together on the gateway's one connection, so no commit falls between them.

## Operations

The gateway's operations are described by `Sources/CerebryteGatewayAPI/openapi.yaml`, a document of its own, since they travel only inside a routed session with a gateway and are never asked of the coordinator ([permissions.md](../permissions.md#model-gateway-operations)). Every operation is a request inside a session, from any origin, checked by the gateway for the session's peer under the roster it holds. Responses may gain members in a later release: a client ignores members it does not know.

| Operation | Request | Permission | Answer |
|---|---|---|---|
| `listModelRoutes` | `GET /model/routes` | `model.invoke`, scoped by `model_routes` | `{"routes": [{"name", "dialect", "model", "max_tokens", "prices", "versions", "betas", "efforts", "fallbacks", "fallback_prices"?}]}`: the routes the peer may use, in the routes file's order, each with the members of the routes file ([Routes](#routes)) a client needs to build a request the route takes; `efforts` always, empty for a route that lists none, and `fallback_prices` only when `fallbacks` is true. None of them is a secret: the file holds no credential and no destination |
| `startModelRequest` | `POST /model/requests?version=<v>&beta=<b>...`, a start body | `model.invoke` for the object's route | 202 `{"request_id"}` ([Starting](#starting)) |
| `readModelStream` | `GET /model/requests/{request_id}/stream?offset=<n>&wait=<s>` | `model.invoke` for the request's route | `{"offset", "bytes", "upstream"?, "end"?}` ([Reading](#reading)) |
| `cancelModelRequest` | `POST /model/requests/{request_id}/cancel` | `model.invoke` for the request's route | 204 ([Canceling](#canceling)) |
| `getModelUsage` | `GET /model/usage?scope=identity\|fleet&identity=<id>&from=<day>&to=<day>` | `model.usage.read`, scoped by `own` | `{"retained_from", "days": [{"day", "requests", "charged", "running"}], "months": [{"month", ...}], "budgets": [{"budget", "limit"?, "charged", "resets_at"}]}` ([Reading the journal](#reading-the-journal)) |

The gateway first asks whether the peer holds a live `model.invoke` grant whose condition a session meets, whatever its scope (`GrantEvaluator.holds`, with no route and no evidence): when it does not, the listing is 403 with the evaluator's reason, `permission_not_granted` for a peer with no binding to it, `binding_expired` for one whose bindings to it have all expired, and `presence_required` for one whose only grant of it carries `condition: device`, since a session carries no presence. When it does, each route is evaluated with its name as the request's `model_routes` attribute ([grants.md](grants.md#steps)), and the answer is 200 with the routes allowed: an exact entry, a `prefix*` entry, or a grant with no `model_routes`, which covers every route. A peer that covers none of them is answered 200 with an empty list. Past the roster's bound it is 503 `roster_stale`. Each decision that settles the answer is counted in `authz_decisions_total`, with `verifier` `gateway`: the refusal, or each route's.

The routes come from the routes file the gateway is given ([Routes](#routes)). A suggested `max_cost` is not listed yet.

`getModelUsage` asks the same first of `model.usage.read`, 403 with the evaluator's reason when the peer holds no live grant of it a session meets. Then its query: `scope` `identity`, the peer's own requests unless `identity` names another roster id, or `fleet`, which names none; a query that breaks a rule is 400 `invalid_query`, with the rule as its `detail`. Then the grant is evaluated for it, with the request's `own` attribute true only for the peer's own identity ([grants.md](grants.md#steps)): a grant scoped `own` reads its own identity's requests alone, and is 403 `out_of_scope` for another identity's and for the fleet's, which only an unscoped grant reads. A read the grant allows then spends one of the peer's usage reads a minute, `model_usage_reads_per_minute`, 6 by default ([operations.md](../operations.md#gateway-settings)), since each sums a window of the journal: past it the read is 429 `rate_limited` and reads nothing; the document names the wait as `Retry-After`, which a response in a session does not carry, so the client backs off on its own. A read refused before it spends none. The reads are held in memory only, as the starts are, so a restart makes them whole, and no answer is kept to be given again: each read sums the journal as it stands, its running requests among it. Past the roster's bound it is 503 `roster_stale`, and a journal that cannot be read is 503 `store_unavailable`. Each decision that settles the answer is counted in `authz_decisions_total` with `permission` `model.usage.read`, and each read once in `model_usage_reads_total` under its result ([operations.md](../operations.md#gateway-metrics)); a read refused `rate_limited` is logged `model_usage_reads_rate_limited`, once a minute for each identity at most.

### Refusals

Every refusal is a `Problem` with a stable `reason`, each one the control API already answers, with the status and `Retry-After` the coordinator gives it; a test holds the two mappings equal. The exceptions are the model request's own reasons ([Reasons](#reasons)). Inside a session, once a request's frame opens, the gateway charges it to its peer's request budget and checks it in this order, as the coordinator does: over the budget, 429 `rate_limited`, and the session goes on; while the clock refuses new work, 503 with the clock's reason; while the gateway is not serving, 503 `session_unavailable`, after which every session ends; a request for no operation of the document, 404 `not_found`; and a response too large for a frame, 500 `response_too_large`. A response in a session carries no `Retry-After`. A hello or frame the session table refuses is refused as the coordinator refuses it ([session.md](session.md#over-the-api)), and a frame over the largest a frame may be is 413 `body_too_large`, before anything of it is read. While the gateway answers no session, a hello is 503 `session_unavailable`, with `Retry-After`, as is one the gateway took while a roster that ends its standing was adopted, whose session ends before it opens: that refusal is logged with its peer every time, as one made after its signatures verified, and is counted `unfinished` in `handshakes_total`, as its session ends pending. A finish that arrives once the gateway is not serving is refused and logged the same way, and its session ends as it opens; the table has counted it opened, and it is counted nothing more, so each hello counts once ([operations.md](../operations.md#gateway-metrics)). A request answered while a roster that ends the standing was adopted is answered 503 `session_unavailable` in its place, and every session ends.

## Not yet

The vault's holding of the credential; and the delivery of a clock reset to it.

## Test vectors

[`spec/vectors/model-request.json`](../../spec/vectors/model-request.json) holds a `verifier` block (fleet id, the gateway's id, the default session peer, `now`, the limits, the console-only permissions, a genesis anchor with base64 public keys, and the names of the roster objects to accept in order against it), an `objects` map from name to base64 start body, and a list of cases. Run each case at `now` with a fresh replay store and an empty journal, against the last roster, with its epoch as the highest seen. Each step names a start body and has an `expect` value, checked by a gateway in a session whose peer is the step's `peer`, or the verifier block's when absent:

- A new request is committed with the step's `reservation`, or 0 when absent, then journaled under its signer and unique id with its object's content hash: `accepted`, with the hex `content_hash`.
- A request the replay store holds is `repeat` when the journal holds it with the same content hash, and `replayed` otherwise.
- Anything else is the reason it is refused for.

The cases cover the reasons above, the decided ones first: an accepted request, a wrong digest, a wrong audience, a signer that is not the session's peer, an expired copy, a repeat with another body, and a reservation over `max_cost`. Then come malformed and oversized start bodies, the body's size, members and bounds (`max_cost` of 0, `-0`, 2^53 − 1, 2^53 and 2^63 among them), a `max_cost` altered after signing, a reused salt, an all-zero salt (alone, expired, and with another provider request), a salt with a single nonzero byte, an object under an all-zero body section salt, the lifetime, a presence-signed copy, exact and mirrored repeats, a repeat from another peer, a reused unique id, the check order, and the signed-object reasons the gateway reaches. The oversized start body is 4 194 305 bytes, so the file is about 5.9 MB. Regenerate it with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write`, which leaves it as it is while its cases are unchanged and still verify.
