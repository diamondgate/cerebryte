# Sessions

Status: the library is implemented in `CerebryteSession` (the handshake, the two contexts, frames and their messages, and both sides' state), with test vectors in [`spec/vectors/session.json`](../../spec/vectors/session.json). The coordinator answers handshakes and serves sessions over its API ([Over the API](#over-the-api)). The initiator's side is built in the `CerebryteSessionClient` library ([The client](#the-client)), and the `cerebryte` command-line client uses it ([cli.md](../cli.md)), carrying it over the API to a coordinator on the same Mac or, on a listener beyond loopback, on another. Routed sessions, whose responder is a node other than the coordinator, are built in both libraries: the initiator, the responder and the client take the service they open ([Routed sessions](#routed-sessions)). The coordinator forwards them to their responders over the links those hold to it ([link.md](link.md)), and refuses as `wrong_audience` only a routed hello addressed to its own roster id. A responder whose roster id is `coordinator` cannot be reached as a routed responder, as its hello's audience would be the coordinator's own: initiators and clients refuse to open one ([The hello](#the-hello)).

A session carries API requests and their responses between an initiator (a client, such as an operator's device) and a responder, encrypted end to end. The responder is the coordinator, or, in a session the coordinator routes, a node holding a serving permission, which then answers the requests in the coordinator's place ([Routed sessions](#routed-sessions)). The session is opened by a signed three-message handshake and carried in two HPKE ([RFC 9180](https://www.rfc-editor.org/rfc/rfc9180)) contexts, one in each direction.

```mermaid
%%{init: {"sequence": {"diagramMarginX": 160}}}%%
sequenceDiagram
  participant I as Initiator
  participant R as Responder
  I->>R: session-hello<br/>signed, with Ki
  Note over R: checks and records the hello,<br/>then makes Kr
  R->>I: session-accept<br/>signed, with Kr and<br/>the encapsulation to Ki
  Note over I: checks the accept<br/>under its own roster
  I->>R: finish frame: session-finish<br/>sealed to Kr
  Note over R: opens and checks the finish:<br/>the session is open
  I->>R: request frame
  R->>I: response frame
  I->>R: close frame
```

What stays in the clear, and to whom:

- **A relay**, not yet built, is to carry the handshake and the sessions it opens, and never enrollment, the directory read or the authority's publications outside a session: a client that reaches the coordinator through a relay reads rosters inside a session. The coordinator refuses anything else from a relay ([Origin](#origin)). It sees each frame's session id, counter and bucketed size, and the hello and the accept, which are signed but not encrypted: so it reads the fleet id and the roster ids of both parties. As designed, it is also to hold the `relay-admission` record ([relay.md](relay.md#admission)), which lists the roster id, identity key and uses of every identity marked for the relay, active and unexpired, connected or not, and to see each `relay-sign-in` with its signer's id and use. It sees each frame's type byte, the responder hint, the hello and accept header fields (roster version, epoch, times and suite), the Problem reason of a refused hello or frame (`signer_not_active` shows that an identity is suspended), and a catch-up hello's object type, which tells it the device's roster is behind.
- **The coordinator, on a routed session**, sees what a relay sees, and the origin the session opened on. It forwards the hello, the accept and every frame unchanged, and holds no key of the session ([Routed sessions](#routed-sessions)).
- **On a direct connection** the API is plain HTTP, so whoever can see that traffic reads everything sent outside a session: the hello and the accept; the directory read's answer, and the rosters, checkpoints and clock resets published ([Use](#use)), which hold every identity's id, kind, owner, device class, labels, role bindings, status, expiry, capacity caps and public keys, every node's prekeys, and each clock reset's node and reason; and what enrollment sends in the clear: its token and request ids, the authority's prekey, which from a vault names the vault node and its console, and the `enrollment-response` box's header, which names the id the device asked for to anyone who reads the response under its request id, before any roster lists that id ([enrollment.md](enrollment.md#routing), [sealed-box.md](sealed-box.md)). The rosters also carry each key's protection record and each identity's presence key. The scrape listeners, off unless given a loopback address, serve each node's id as a `node="<id>"` label over plain HTTP ([metrics.md](metrics.md)). For now the coordinator listens on a loopback address only, so that is whoever can watch its Mac's loopback traffic. The coordinator itself, and anyone who reads its database, holds all of the rosters too.

None of that gives anyone control, which the signatures and the session keys keep. But it is readable, so a roster id should tell nothing about its device or whose it is: the enrollment tooling draws random ids ([enrollment.md](enrollment.md#token)). An identity's owner, device class and labels travel with it in every roster, so they are as readable as its id wherever rosters travel in the clear.

Conventions (integers, `short`, `long`, tokens, `||`) are those of [signed-object.md](signed-object.md#conventions). No cryptography is first-party: HPKE, X-Wing, AES-GCM and SHA-256 come from CryptoKit on Apple platforms and swift-crypto (BoringSSL) elsewhere. First-party code frames bytes, pads, binds and keeps counters.

## Handshake

The three messages are signed objects ([signed-object.md](signed-object.md)), so freshness, replay, suite floors, roster standing and their rejection reasons are the signed-object verifier's. Each is signed with its signer's identity key alone, under its roster's version and epoch, and lives 120 s at most. None may carry a presence signature: a session carries no presence evidence, so nothing done in one can satisfy the `device` condition. Their bodies are strict I-JSON; binary members are canonical base64 ([signed-object.md](signed-object.md#conventions)).

| Message | Carried | Signed by | Audience | Body |
|---|---|---|---|---|
| `session-hello` | in the clear | the initiator | `coordinator`, or the responder's roster id in a routed session | `{"responder": "<roster id>", "public_key": "<base64>"}`: the responder's roster id and the initiator's fresh X-Wing public key, Ki |
| `session-accept` | in the clear | the responder | the initiator's roster id | `{"hello_hash": "<base64>", "public_key": "<base64>", "encapsulation": "<base64>", "max_age_seconds": <integer>}`: the hello's content hash, the responder's fresh X-Wing public key, Kr, the HPKE encapsulation to Ki, and the session's maximum age, which is optional and advisory. Any other member is ignored ([The accept](#the-accept)) |
| `session-finish` | in the `finish` frame, sealed to Kr | the initiator | the hello's | `{"transcript_hash": "<base64>"}` ([Transcript](#transcript)) |

The session id is the first 16 bytes of the hello's content hash. They are opaque bytes, not a UUID: a hash prefix has no version or variant bits, so nothing may check one as a UUID. Written as text, in logs or keys, a session id is its 32 lowercase hex digits, and no other spelling is accepted. Replay is kept per signer and unique id, so another identity could sign a hello with the same unique id; the content hash covers the signer, so it cannot take the same session id. Ki and Kr are 1216-byte X-Wing public keys and the encapsulation is 1120 bytes. Hashes of handshake messages are their **content hashes** ([signed-object.md](signed-object.md#identity-replay-and-hashing)), which never cover signature bytes: a mirrored or recombined signature changes no hash.

Ki and Kr are software keys, made fresh for one session and held in memory only. The responder drops Kr when its pending session takes a frame. The initiator drops Ki once an accept passes; a refused accept leaves it, so a forged accept cannot end the handshake. Each context keeps only the keys HPKE derived. Identity keys only sign, so they can stay in secure hardware.

### The hello

Any active identity of any kind may open a session. A responder answers the one audience of the service it serves: `coordinator` for the coordinator's own sessions, and its own roster id for a routed service. So a hello for one responder is refused at any other: `wrong_audience` when it is addressed to another audience, and `responder_mismatch` when it is addressed to the same one but names another responder, as a hello to the coordinator that names another node. A routed hello is checked by its responder with every check below, with a replay store of its own. The one exception would be a responder whose roster id is `coordinator`: a routed hello to it would be addressed to `coordinator`, the coordinator's own audience, so it could not be told from a hello to the coordinator. Such a responder cannot be reached as a routed responder: an initiator refuses to open a routed service with it (`responder_not_serving`) before it signs anything, and the client, once its roster is fresh, refuses it before it sends anything. Whether the roster reserves the id is open ([#50](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8129900740)). The responder checks a hello in this order and stops at the first failure:

| Check | Reason |
|---|---|
| Every signed-object check under the responder's roster, audience `coordinator`, or the responder's own roster id for a routed service, replay included | the signed-object reason |
| It is signed by a roster identity's identity key alone, with no presence signature | `signers_not_authorized` |
| The body is strict I-JSON with exactly its two members | the body reasons of [roster.md](roster.md) (`malformed_body`, `unknown_field` and the rest) |
| `responder` is the responder's own roster id, so a routed hello whose `responder` is not its audience is refused | `responder_mismatch` |
| `public_key` is an X-Wing public key HPKE will encapsulate to: the check a prekey's key passes ([sealed-box.md](sealed-box.md#prekeys)) | `invalid_public_key` |

Then the hello is recorded against replay under (signer, unique id), so each hello opens one pending session at most; a concurrent copy is `replayed`. A session id names one hello, of one signer. A hello refused at any check is not recorded. Only after recording does the responder make Kr, open its sending context and sign the accept: a sender that is not an active identity of the roster costs the responder one signature check.

The accepted hello becomes a **pending** session. It takes one frame, the finish: the first frame it is given, whether that opens the session or is refused. Any later frame is `pending_ended`. How long a pending session waits for its finish is the responder's setting.

### The accept

The initiator checks the accept under its own roster, in this order:

| Check | Reason |
|---|---|
| Every signed-object check, audience the initiator's own roster id, except replay: nothing is recorded | the signed-object reason |
| It carries no presence signature | `signers_not_authorized` |
| It is signed by the responder the hello named | `responder_mismatch` |
| Its suite is the hello's | `suite_mismatch` |
| The responder holds the permission of the service the initiator opened ([grants.md](grants.md)): `node.route` for the coordinator, `node.model.serve` for a model gateway. That is an active, unexpired identity with a live binding to a role that grants it. A verified roster grants either only to `node` identities and only with no condition | `responder_not_routing` for the coordinator, `responder_not_serving` for a routed service ([decided on #50](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8018829421)) |
| The body is strict I-JSON with its three members, each required, and `max_age_seconds` when present, an integer from 1 to 86,400; any other member is ignored | the body reasons |
| `hello_hash` is the hello's content hash | `transcript_mismatch` |
| `public_key` is an X-Wing public key HPKE will encapsulate to | `invalid_public_key` |
| HPKE takes `encapsulation` to set up the responder-to-initiator context with Ki | `invalid_encapsulation` |

The accept's members:

- `hello_hash`, `public_key` and `encapsulation` are required, as the table above says.
- `max_age_seconds` is the longest the responder keeps the session open, in seconds. A responder of this release always sends it: the coordinator sends its `session_max_age_seconds` ([operations.md](../operations.md#coordinator-settings)). It is signed with the rest of the body and bound into the transcript, like every member. It is advisory: the responder still ends the session at its own maximum age whatever the initiator does, and nothing of the session's authentication, keys or authority depends on it. When present it must be an integer from 1 to 86,400. A wrong type or a value out of range is `malformed_body`, and a fraction or an exponent is `non_integer_number`, as for every number. A `null` is `unknown_field`, since optional members are omitted, never null. When it is absent, as from a responder of an older release, the session has no stated maximum age, and the client reopens it only after a refusal, as before ([The client](#the-client)).

The initiator ignores any member of the accept's body other than those four, so a responder of a later release can add one and older initiators still open the session. Such a member may only be advisory: an initiator that does not know it opens the session all the same, so nothing of the session's authentication, keys or authority may depend on it. Ignoring a member loosens nothing else. The strict I-JSON scan covers the whole body, so a member given twice, a member name outside ASCII or a number that is not an integer is refused wherever it is (`duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`). An integer of any size in an ignored member is taken, as long as the body is integer-only: the scan refuses fractions and exponents, never magnitudes. A known member is matched by its name with escapes resolved, so an escaped name is no member to ignore, and a required member that is missing, or a known member of the wrong type, is `malformed_body`. An ignored member is signed and hashed like every other byte of the body: the signed-object checks come before the body is read, and the accept's content hash, which binds the `i2r` context and the transcript, is over the body as signed. So a member changed on the way fails the signature (`body_digest_mismatch` or `invalid_signature`), and an accept signed with other advisory members binds the finish to another transcript. An initiator of a release before `max_age_seconds` ignores it under this rule. This is the accept's rule alone: the hello and the finish keep exactly their members, and any other is `unknown_field`.

An accept is not recorded because it is bound to one hello by its hash and opens a context only with Ki, which exists for that hello alone. The initiator takes one accept, the first that passes; any accept after it is `pending_ended`. The accept's `issued_at` minus the initiator's clock is the **clock offset**, which the initiator can show its user.

The initiator then opens its sending context to Kr, signs the finish and seals it in the `finish` frame. The session is open on the initiator's side.

### The finish

The responder opens the `finish` frame and checks the finish it holds, in this order:

| Check | Reason |
|---|---|
| The pending session has taken no frame before | `pending_ended` |
| The frame parses ([Frames](#frames)) | `malformed_frame` |
| Its session id is the hello's | `wrong_session` |
| Its type is `finish` | `unexpected_frame_type` |
| Its counter is 0 | `counter_out_of_order` |
| HPKE takes its encapsulation to set up the initiator-to-responder context with Kr | `invalid_encapsulation` |
| The ciphertext opens, and its padding is right | `frame_unseal_failed`, `invalid_padding` |
| Every signed-object check under the roster the hello was checked under, audience the hello's, except replay | the signed-object reason |
| It carries no presence signature | `signers_not_authorized` |
| It is signed by the hello's signer | `initiator_mismatch` |
| The body is strict I-JSON with exactly its one member | the body reasons |
| `transcript_hash` is the transcript hash | `transcript_mismatch` |

A finish is not recorded: it opens only under Kr, which exists for one hello alone. Once it passes, the session is **open** on the responder's side.

A party that cannot make a key, sign, or set up its sending context or seal in it refuses with `key_generation_failed`, `signing_failed` or `sealing_failed`. The peer's key has already passed the key check by then, so a sending context that cannot be set up is the cryptographic library's failure, not the peer's.

## Contexts

Both contexts use the sealed box's suite ([sealed-box.md](sealed-box.md#layout)): HPKE base mode with the X-Wing KEM, HKDF-SHA256 and AES-256-GCM. Nothing is negotiated.

| Direction | Sealed to | Opened with | `info` |
|---|---|---|---|
| Responder to initiator (`r2i`) | Ki, by the responder after it records the hello; the encapsulation travels in the accept | Ki | `short("cerebryte/v1/session/r2i") \|\| hello hash \|\| SHA-256(Kr)` |
| Initiator to responder (`i2r`) | Kr, by the initiator after it checks the accept; the encapsulation travels in the `finish` frame | Kr | `short("cerebryte/v1/session/i2r") \|\| hello hash \|\| accept hash` |

These labels lie outside `cerebryte/v1/object/<type>`, the space signed objects use, and differ from each other, so neither direction's key can open the other's frames.

## Transcript

```
transcript hash = SHA-256(hello hash || accept hash || SHA-256(encapsulation))
```

The hello and accept hashes are 32-byte content hashes, and the encapsulation is the finish frame's: the 1120 bytes that set up the `i2r` context. The `r2i` context binds the hello and Kr, the `i2r` context binds the hello and the accept, and the finish's signature binds the whole transcript, the `i2r` encapsulation included, to the initiator's identity, as the accept's signature binds the `r2i` encapsulation to the responder's. A finish moved into a frame with another encapsulation is `transcript_mismatch`.

## Frames

```
Frame =
  Header
  long(Encapsulation)        on a finish frame alone: 1120 bytes
  long(Ciphertext)           the padded plaintext and a 16-byte tag

Header =
  u16 Version                1
  u8  Type                   1 finish, 2 request, 3 response, 4 close
  SessionID                  16 bytes: the first 16 of the hello's content hash
  u32 Counter                the frame's number in its direction, from 0
```

The 23-byte header, exactly as received, is the associated data of the frame's ciphertext, so an altered version, type, session id or counter does not open. The HPKE context binds the encapsulation, so it is not repeated in the associated data.

A frame parses only when all of these hold; otherwise it is `malformed_frame`:

- `Version` is 1 and `Type` is one of the four;
- a finish frame carries an encapsulation of 1120 bytes, and no other frame carries one;
- the ciphertext is a whole number of 1024-byte buckets, at least one and at most 4 MiB, and the tag;
- nothing follows the ciphertext.

The plaintext is padded as a sealed box's is ([sealed-box.md](sealed-box.md#padding)): `u32 length || payload || zero bytes` up to the next multiple of 1024 bytes. The padded plaintext is at most 4 MiB, so a payload of 4 MiB less 4 bytes is the largest a frame holds. A frame therefore takes at most 4 195 471 bytes: a finish frame holding the largest plaintext (23 + 4 + 1120 + 4 + 4 194 304 + 16). A transport can refuse a longer one before reading all of it; the library publishes the bound as `Frame.maximumCount`.

Each direction counts its own frames from 0. The initiator's finish is its frame 0, so its first request is frame 1; the responder's first response is its frame 0. HPKE's own sequence number moves only when a frame opens, so it stays in step with the counter.

### Opening a frame

A party checks each frame of an open session in this order and stops at the first failure.

| Check | Reason |
|---|---|
| The frame parses | `malformed_frame` |
| Its session id is this session's | `wrong_session` |
| Its type is one this side takes now ([Turns](#turns)) | `unexpected_frame_type` |
| Its counter is the next one in its direction | `counter_out_of_order` |
| The ciphertext opens under the direction's context with the header as associated data | `frame_unseal_failed` |
| The length and padding are right | `invalid_padding` |
| The payload is a message of the frame's type: a request, a response, or nothing for a close ([Messages](#messages)) | `invalid_message` |

A frame refused at any of the first five checks did not open. It is refused, counted and changes nothing: the session goes on as if it had not come, so the next frame in order still opens. HPKE's sequence number moves only when a frame opens, so it stays in step with the counter after any number of refused frames. Anyone who has seen a session id can send such a frame, so none of them ends a session. A frame that opens was sealed in its direction's context, so only the peer can have sealed it: one refused after it opened, as `invalid_padding` or `invalid_message`, ends the session, since both counters have moved past it. A pending session's finish is checked as in [The finish](#the-finish) instead: the first frame it takes ends it, opened or refused.

A reordered, replayed or reflected frame is therefore refused, as is one from another session, and the session goes on. A lost frame leaves the two ends out of step: every later frame of the side that sealed it is refused as `counter_out_of_order`. A copy of a frame delivered ahead of it leaves the frame itself out of order in the same way. An initiator that resends then abandons the session, opens a new one and sends the same bytes again: a read changes nothing, and the same bytes of a signed request are never carried out twice, since the responder records each signed request it accepts against replay by (signer, unique id). A request signed anew is another request. The responder holds the abandoned session until it is idle too long, too old or evicted ([Ending](#ending)).

### Turns

One exchange is in flight per session.

| Side | Takes | Seals |
|---|---|---|
| Initiator, idle | `close` | a `request`, or a `close` |
| Initiator, awaiting a response | `response`, `close` | a `close` |
| Responder, idle | `request`, `close` | a `close` |
| Responder, answering | `close` | a `response`, or a `close` |

Sealing out of turn is refused locally (`out_of_turn`), as are a message too large for a frame (`message_too_large`) and one that breaks the rules below (`invalid_message`). Nothing is sealed and the session goes on.

## Messages

A request holds one API request; a response holds its answer. So any operation of the API travels unchanged.

```
Request =
  short(Method)              1 to 16 bytes, each A to Z
  long(Path)                 the path and query: "/" then bytes 0x21 to 0x7E
  short(ContentType)         empty, or bytes 0x20 to 0x7E
  long(Body)

Response =
  u16 Status                 100 to 599
  short(ContentType)         empty, or bytes 0x20 to 0x7E
  long(Body)
```

An empty content type means none, and then the body must be empty. Nothing may follow the body. A payload that breaks any of these is `invalid_message`.

## Ending

A session ends for one of these reasons, and stays ended: every later frame, sealed or opened, is refused as ended.

| End | When |
|---|---|
| `peer_closed` | A `close` frame opened. A close is sealed in its direction's context, so only a party to the session can end it, and its payload is empty |
| `closed` | This side sealed a close, or its cryptographic library failed while sealing |
| `frame_rejected` | A frame opened and broke the rules of its padding or its message ([Opening a frame](#opening-a-frame)) |
| `frame_limit` | 2^32 frames were sealed or opened in one direction, far under the cipher's limits |

A frame that does not open ends nothing. Session state lives in memory only. A responder that restarts has ended all its sessions, and there is no resumption.

A client that closes its session before it opens a new one, as [The client](#the-client) requires, makes sure the responder no longer holds the old one first: the responder counts it toward the identity's limit until then ([Roster changes](#roster-changes)). It does the same when it ends the session for a roster past the bound (`client_roster_stale`) or a worker's session past the worker's own maximum age for it (`client_session_aged`), though it opens the next session only later, once its roster is fresh. It sends the same `close` again at once when no answer comes back, up to `session_close_retries` times: 2 by default, from 0 to 5, a worker's setting ([operations.md](../operations.md#worker-settings)); the command-line client and the TUI use the default. Every attempt, the retries included, falls within one deadline of 60 s on the client's monotonic clock, the library carrier's limit on one request, so retries never lengthen the close past what one request may take: past it, the attempt in flight is canceled and not waited for, so a carrier that finishes it only at its own limit does not hold the client either. An answer with no frame, an answer with a frame, which the responder sends only for a session it ended as the close arrived, and any `session_unknown`, which a copy of a close is answered with once the first ended the session and any close of a session the responder no longer holds, each count as closed. Any other refusal is an answer, so the close is not sent again, but it says nothing of the session. Unconfirmed either way, the client logs `session_close_unconfirmed` with the session id, the responder and the service, and goes on all the same; a close cut short because its caller was canceled is neither sent again nor logged. The close a client sends at exit, when no hello follows, is sent once.

### Roster changes

The parties also end a session when the roster moves under it. The library carries no roster past the handshake, so the responder and the client do this: the coordinator as below, the client as in [The client](#the-client).

- On each frame, the responder compares the initiator's roster entry and the epoch with those it checked the hello under, and closes the session on any change: `roster_entry_changed` or `epoch_changed`. Each read inside the session still evaluates the initiator's grants against the current roster.
- An identity's `relay` mark is part of its roster entry ([roster.md](roster.md#relay)), which the responder compares for its initiator and the client for its responder, so adding or removing a use ends that identity's sessions as `roster_entry_changed`. Marking the coordinator `route` therefore ends every client's and worker's session with it, once.
- Each time the responder adopts a roster, it sweeps its open sessions in the same way, so a count of open sessions never includes one whose peer was suspended or revoked.
- A routed session is swept in the same way by its responder, the gateway, and by the coordinator, which compares the gateway's roster entry too, a new identity key included, and also ends the session as `responder_not_serving` once the gateway may no longer serve, whether or not it holds a link; it checks a gateway's link again against each roster it adopts, on each sweep and once the gateway's binding expires ([Routed sessions](#routed-sessions)). The responder does not check its own serving permission: the initiator checks it of the accept's signer, and the client before each request, as below.
- The client compares the responder's roster entry and the epoch in the same way, and also closes the session when its roster no longer lists the responder as holding the permission of the session's service now, as when a binding or the identity expired or its role was edited: `responder_not_routing`, or `responder_not_serving` for a routed service. Its closure therefore depends on the roster it holds, which it refreshes before a request once that roster is past the freshness bound.
- At the limit of sessions per identity, the responder ends one of that identity's sessions to make room, so a client that ended without a `close` does not lock its owner out. It ends the identity's oldest pending session first, oldest by the order the responder took them in, if it holds one: a pending session carries no request, so ending it costs its client at most one handshake made again, where ending an open one can withdraw a request or end a session its client still uses. The pending session may be the client's own earlier hello, as after an accept it refused for a newer roster than its own or one whose accept a relay withheld ([Origin](#origin)), or a handshake still in progress of another client of the same identity, as a worker's other session or a command-line client beside the TUI. Pending sessions still count toward the limit, so a relay cannot have the responder hold any number of them for one identity. Only with no pending session does it end an open one: the longest-idle of those with no request being answered, or, when every one has a request being answered, the longest-idle of them, whose request is withdrawn. A session whose claim waits for work is therefore ended only when every other session of the identity has a request being answered too.
- A client whose `close` was lost on every retry ([Ending](#ending)) can briefly hold one session more than it means to. Its next hello ends the session that close was meant to end only when, under the rule above, that session goes first; otherwise it ends another, as a worker's control session with no request being answered whose last frame came before the abandoned session's. That case is recorded in the client's log as `session_close_unconfirmed`, not prevented.
- With a session no client uses still held, as one whose `close` was lost, and the identity's other client's handshake pending, a hello at the limit ends that live handshake, not the unused session. The other client's finish is answered `session_unknown`, and it shakes hands again ([The client](#the-client)); that hello ends the unused session if it finds no pending session. Each client shakes hands again a bounded number of times per request, so two clients of one identity cannot keep ending each other's handshakes.

How quickly a revocation ends a session is therefore how quickly the roster reaches the parties.

## Use

What travels in a session:

- **Reads** must travel inside a session.
- **Signed operations** must travel inside a session, but for five that the coordinator answers outside a session as well as inside one (below). Each is signed by itself either way.
- **The claim long-poll** travels inside a session, as every signed operation but those five does. A claim waits for work for up to its `wait_seconds`, and a session carries one request at a time, so a claim holds its session while it waits: a worker claims in a session of its own, beside the one for its other requests, and `sessions_per_identity` is at least 2 for that.
- **The handshake, enrollment and the health check** never travel in a session: they come before one, or need none.
- **The command-line client** sends everything through its session.
- **Workers** send their heartbeats, starts, results, prekeys and metrics reports through one session, their control session, and their claims through a second, their claim session; their enrollment goes outside both ([worker.md](worker.md#sessions)). A worker sends nothing again in a new session itself: what it sends again is its engine's to decide.

A claim whose connection closes before its answer is sent is withdrawn and never offered a job. That leaves the claim with no response, so the coordinator ends its session (`exchange_abandoned`), and the next frame naming it is answered `session_unknown`: the worker opens a new session and sends the same claim again, which is answered with the offer made to it, if one was made before it was withdrawn. A withdrawn claim was recorded against replay, so with no offer made the same bytes are refused `replayed`, and the worker signs a new claim. A session that ends for any other reason while its claim waits (its peer's `close`, its maximum age, an eviction, a roster change, a reset of the coordinator's clock) withdraws the claim the same way, and its frame is answered `session_unknown`. A session is not idle while its request is being answered, so a waiting claim never makes its session idle. The answer to a claim carries `Connection: close`: the coordinator watches the connection while the claim waits, which reads it on past the request, so it closes the connection once the claim is answered, and the next request goes on a new one. Every other request a frame carries runs to completion and is answered, whether or not its connection stays open, so none is half applied.

Anyone on the path who can reset or cut a claim's connection therefore ends its session as well as the claim. That costs the worker only a new handshake and the claim's wait, an effect on availability alone: nothing of the session or the claim can be read, forged or applied twice for it, and someone on the path could cut the connection anyway.

Outside a session, every read and every signed operation but five is refused `session_required` (401) before its body is read, so nothing of it is read, checked, recorded or charged, and ahead of any refusal for the coordinator's clock. Only what the API checks of the request line and headers comes first: a content type the operation does not take is refused 415, and a path parameter that does not parse 400. The five the coordinator answers either way, marked `session: optional` in the API description, are the directory read, which a client needs to check a handshake before it holds a session; and the roster, roster checkpoint, clock reset and relay admission record ([relay.md](relay.md#admission)), whose authority is no roster identity and so can hold no session to send them in. Each of the five is a whole signed object, checked against the trust file and recorded against replay, so a session would add nothing to its authentication, and each waits for one of the coordinator's [verifications](../operations.md#the-cap-on-verifications) outside a session. A worker of an older release, which sends its claims outside a session, is refused them ([operations.md](../operations.md#going-back-to-an-older-engine)).

The rule is the same wherever the coordinator listens, on loopback or beyond it, and never depends on the caller's address: nothing but the handshake, enrollment, the health check and those five operations is answered outside a session, and through a relay neither enrollment nor those five are ([Origin](#origin)). The relay admission record, which says whom the relay admits, is `direct` as enrollment is: never through a relay, inside a session or outside one.

### Origin

Every request has an origin: the listener it arrived on, the coordinator's own (`direct`) or a relay's (`relay`). The coordinator knows it from where it took the request, never from anything the request or its client says, so no header, body or signature can claim one. It is never sent or signed, and nothing on the wire changes with it. A request the coordinator's own process makes of its handlers, as its own enrollment does, is direct. A request whose origin nothing set is answered as a relay's, so a way in that forgets to set one fails closed. No relay ingress exists yet: today every request the coordinator answers arrives on its direct listener.

Only an identity whose roster entry is marked `client` ([roster.md](roster.md#relay)) shakes hands through a relay. Any other's hello there is refused 403 `relay_not_allowed` once its signatures verified, it was recorded against replay, it was within the coordinator's session limits and it was charged to its signer's handshake budget; nothing is held or ended for it. The `route`, `push` and `serve` marks do not count, and only an operator or client device can be marked `client`, so no other kind of identity opens a session through a relay. A direct hello needs no mark. A routed hello through a relay also needs its responder to carry the `serve` mark, or it is refused `relay_not_allowed` ([Routed sessions](#routed-sessions)).

A session has the origin of its hello, and keeps it. A finish or a frame from any other origin finds no session: it is answered `session_unknown` exactly as a frame naming no session is, the same status and bytes, and counted the same way, and it changes nothing of the session: not its turn, its counters, its activity or the time of its previous frame. The session goes on on its own origin.

An operation's `transport` and `session` say which origins may ask it ([permissions.md](../permissions.md)):

- From the direct listener, any operation, inside a session or outside one as its `session` says.
- Through a relay, only an `any` operation, and an `optional` one only inside a session: on a relay, `optional` means `required`. A `direct` operation, enrollment's, is refused there inside a session and outside one.

What its origin may not ask is refused 400 `transport_not_allowed`, from its operation alone, before its body is read and ahead of `session_required` and any refusal for the clock: nothing of it is read, checked, recorded or charged. As for `session_required`, only what the API checks of the request line and headers comes first. Inside a session it is refused ahead of `session_not_allowed`; it is charged to the peer's request budget as any request in a session is, and the session goes on. Every such refusal is counted in `transport_refusals_total{operation}` and logged as `transport_not_allowed` at most once a minute per operation ([operations.md](../operations.md#sessions)).

`sessions_per_identity` counts an identity's sessions of every origin together. A hello at that limit ends one of the identity's sessions as [Roster changes](#roster-changes) says, whatever its origin, so a hello through a relay can end a direct session of the same identity when that identity is marked `client`, as no other identity's hello through a relay is held. The hello must verify under that identity's own key, so no one else can sign one, but a relay can bring such hellos about without the key: by withholding the accepts of the identity's hellos, it makes the client shake hands again with fresh ones, and each is held pending, counted toward the limit, until its wait ends. Each such hello at the limit ends the identity's oldest pending session first, which is one of those withheld hellos or a handshake in progress of another of the identity's clients, so it ends an open direct session only when the identity holds no pending session: then the longest-idle first, and those with a request being answered last. Such hellos are held no faster than the identity's handshake budget lets them be ([operations.md](../operations.md#rate-limits)).

### Over the API

The coordinator answers sessions as the identity its enrollment pinned ([enrollment.md](enrollment.md#the-coordinator)), once the key in its state directory is that identity's and while its roster lists the identity as current. Until then every session operation answers `session_unavailable` (HTTP 503, with `Retry-After`). Three operations carry a session, none of them inside one:

| Operation | Request | Answer |
|---|---|---|
| `GET /sessions/responder` | none | `{"responder": "<roster id>", "suite": 1}`: the identity to name in a hello and the suite it signs with. A hint only: the initiator checks the accept under its own roster |
| `POST /sessions` | the hello, as `application/vnd.cerebryte.signed-object` | 200 with the accept, as `application/vnd.cerebryte.signed-object` |
| `POST /sessions/frames` | one frame, as `application/vnd.cerebryte.session-frame` | 204 with no body for a `finish` or a `close`; 200 with the response frame for a request. A session the coordinator ends as a frame arrives (idle, too old, or its roster changed) is answered 200 with a `close` frame |

The session a frame belongs to is read from its header. Refusals carry a `Problem` whose `reason` says what failed:

| Reason | Status | When |
|---|---|---|
| a hello's or finish's reason ([Handshake](#handshake)) | 400, 403, 409 as for a signed request; 401 for `pending_ended` | the hello or finish was refused. A refused finish ends its pending session |
| `session_capacity` | 503, with `Retry-After` | the coordinator holds as many sessions, or pending sessions, as its settings allow |
| `rate_limited` | 429, with `Retry-After` | the hello's signer is over its handshake budget ([operations.md](../operations.md#rate-limits)), charged only once the hello is within the coordinator's session limits. Nothing is held for the hello |
| `relay_not_allowed` | 403 | the hello came through a relay, and its signer's roster entry has no `client` mark ([Origin](#origin)). It was recorded against replay and charged to its signer's handshake budget; nothing is held or ended for it |
| `verification_busy` | 503, with `Retry-After` 1 | the coordinator runs as many checks of signatures nothing has authenticated yet as it allows ([operations.md](../operations.md#the-cap-on-verifications)). The hello was not checked or recorded: send the same bytes again |
| `session_unknown` | 401 | the frame names no session the coordinator holds: never opened, ended, held before a restart, or held for another origin ([Origin](#origin)); or a routed frame's answer was lost, which ended its session ([Routed sessions](#routed-sessions)). Open a new session |
| `frame_refused` | 400 | the frame was refused before it opened, at any of the first five checks of [Opening a frame](#opening-a-frame). Its session goes on. A client that resends, whose own frame is refused, opens a new session and sends the same bytes again ([The client](#the-client)) |
| `invalid_padding`, `invalid_message` | 400 | the frame opened and broke the rules, which ended its session |
| `responder_not_serving` | 403 | a routed hello names a responder that is not an active node holding the service's serving permission in the coordinator's roster ([Routed sessions](#routed-sessions)) |
| `responder_unavailable` | 503, with `Retry-After` | a routed hello names a responder that holds the permission but no link to the coordinator, or the link did not take a routed hello or frame, or did not answer a hello in time or answered it with what the coordinator cannot pass on, or the responder had no place for the hello or frame ([Routed sessions](#routed-sessions)). A frame so refused never opened |

Inside a session, a request carries its method, its path with any query, its content type and its body; a response carries its status, content type and body. No other header travels either way, `Retry-After` included. The coordinator answers each request with its operation's own handler, with the session's peer as the reader, so every check the operation makes runs unchanged: a read is evaluated against the peer's grants under the current roster, and a signed request is checked on its own signature, whoever's session carries it. A session adds no authority, with one exception: a recent frame of the node's own session is evidence that the node is there, which counts a heartbeat refused for its time toward the node's liveness and toward nothing else ([Liveness](#liveness)). A request for an operation the session's origin may not ask is answered `transport_not_allowed` (400) ([Origin](#origin)), one for an operation that never travels in a session `session_not_allowed` (400), a path the API does not have `not_found` (404), a response too large for a frame `response_too_large` (500), and a request over its peer's request budget `rate_limited` (429, without `Retry-After`); the session goes on after each. A second request sent before the first is answered is refused (`unexpected_frame_type`) and changes nothing: the first is still answered. A session that ends while one of its requests runs gets no response to that request: what the request did stands, but its answer is withheld, and the frame is answered `session_unknown`, which fails closed. That holds whatever ended the session: a roster the request itself publishes that changes the peer's own entry or the epoch, which ends the session as it is adopted, before the response is sealed; and equally the sweep finding the session past its maximum age, or a roster adopted on another connection changing the peer's entry, while the request runs. The client then opens a new session and sends the request once more ([The client](#the-client)). The coordinator records every signed request it accepts against replay, so an exact repeat is never carried out twice, but not every repeat is answered as the first was. A job submission is answered with the job it queued, and a cancel or a scheduling tuning as before while it still stands; a claim gets the offer it produced while that stands, a start is acknowledged again while its attempt runs and its node was told so, a result is answered as the first was, and a prekey with the prekey the coordinator holds. Any other repeat is refused, `replayed` for a heartbeat, a metrics report or a directory read: the first may have run all the same, so a client that sent the request again reports it as `outcome_unknown` ([The client](#the-client)). Publish a roster that changes the peer's own entry or the epoch outside a session, or read the roster state afterwards in a new one.

Reads outside a session are answered `session_required` (401), as is every signed operation but the five above. The coordinator's limits on sessions and its log lines are in [operations.md](../operations.md#sessions).

A frame that names a session the coordinator holds but does not open is refused and counted, and does not count as the session's activity: it holds no idle session open and is not among the session's `frames_in`. Anyone who has seen a session id can send one as often as they like, so the coordinator answers each with the one reason `frame_refused` and status 400, whichever check it failed: the check would show the session's state, such as whether a request is in flight or how many frames the session has carried. Only the answer's body and status hide the check: a frame whose type and counter are right is opened, which takes longer than a check that stops at the header, so how long the answer takes can still show where the frame was refused. The counter is in the frame's cleartext header, so anyone on the frame's path sees it anyway. It counts each in `envelope_rejects_total` under the check's own reason, and raises `session_frame_rejected` at most once per window, whatever session the frame names. A frame that opens can be only the peer's, and one that then breaks the rules ends its session, so the coordinator raises `session_frame_rejected` for every one of them, apart from that window.

A session its client abandoned after a refused frame is held until it has been idle for `session_idle_seconds` (an hour by default), since a refused frame is not activity; until `session_max_age_seconds` after it opened; or until a hello of the same identity at its `sessions_per_identity` limit, with no pending session to end, ends it as that identity's longest-idle session with no request being answered, or its longest-idle one when each has one ([operations.md](../operations.md#tuning-the-queue)), whichever comes first.

A copy of a hello is checked in full each time it is sent: its signatures verify, and it is refused before its signer's standing is checked, as `replayed` while it is fresh, `expired` after, or `stale_epoch` once the roster's epoch has moved on. Anyone who saw a hello can therefore make the coordinator refuse it after its signatures as often as they like. The coordinator counts every such refusal, and logs it once per window per signer and reason; the copies of a hello whose session it holds, it logs once while it holds that session.

### Liveness

A request frame of a session the coordinator answers itself shows that its peer sealed it, as only the peer can seal a frame that opens, and sealed it late: the initiator seals a request only after it opened the response to its previous one, or, for its first, the accept (property 8), so the frame was sealed after the coordinator sealed the frame before it. The coordinator times each session's frames on its monotonic clock, which no setting of a wall clock moves: when it seals a response, when it opens a request, and, for the first request, when it began to make the accept. A request frame that opens no more than 240 s after the one before, a heartbeat's 120 s life and the 120 s clock tolerance, is a recent frame: its peer was there within the last 240 s, however long a party on the path held the frame or the one before. That holds for a peer that keeps to its turns; one that sealed frames ahead of its turns could hand them on to be sent later, but it could as well sign heartbeats ahead of their time, which are taken as fresh in their turn: a frame is evidence of the peer only as far as the peer's own key is. A frame that does not open moves nothing, so a copy of a frame, or one refused for its counter, is no evidence.

That evidence is the one thing a session adds, and counts for one thing: a heartbeat a recent frame carried, refused `expired` or `not_yet_valid`, counts toward its node's liveness when its signer is the session's peer and may heartbeat now ([job-queue.md](job-queue.md#node-liveness)). It authorizes no request, reads nothing of the heartbeat's body, and changes no answer. Only a session the coordinator itself answers, with the peer as its initiator, that opened on its direct listener is evidence: a frame of a session that opened through a relay never is, however recent, so a heartbeat it carries is credited nothing ([Origin](#origin)). No routed session is evidence either.

### The initiator's roster

The initiator checks the accept under its own roster, so that roster must be current. The client holds it to the compiled bound that workers apply to work without secrets, measured the same way, by the age of its newest roster checkpoint ([permissions.md](../permissions.md#roster-staleness)): it refreshes its roster through the signed directory, and opens no session once it is past that bound.

### The client

The client keeps its state in its own state directory, under the rules of a worker's (owner-only, mode 0700): `client.sqlite` (database kind `client`, mode 0600, with a snapshot in `snapshots/` before migrations are applied to an existing database), holding the identity enrollment pinned, its roster chain from version 1, the newest checkpoint, the replay records of its rosters and the job specs it submitted, against which it judges their results ([cli.md](../cli.md#jobs)); `fleet-trust.json`; and its identity key file ([enrollment.md](enrollment.md#operator-devices)). It loads the chain at every start, verified again from the trust file, and does not start on one that fails. Nothing of a session is written.

It opens a session when it first needs one:

1. Its roster must be fresh, as [above](#the-initiators-roster). When it is not, the client asks the directory for the rosters after its newest and the newest checkpoint, each request signed by its own key under that roster, and adopts every roster and checkpoint that verifies, from an answer or from a refusal that carries them. Still past the bound, it opens no session (`client_roster_stale`, distinct from the handshake's and the coordinator's `roster_stale`).
2. It asks the coordinator which responder answers sessions. The answer is a hint: the client sends a hello only to a responder its own roster lists as an active, unexpired node holding `node.route`, and asks the directory once for a newer roster when it does not. Otherwise it refuses the responder (`responder_not_routing`) without sending anything to it. A roster that went past the bound while the hint came back opens no session either (`client_roster_stale`). For a routed service the caller names the responder by its roster id, from its own configuration, and the client asks for no hint. It sends a hello only once its roster lists that id as an active, unexpired node holding the service's permission, `node.model.serve` for a model gateway, asking the directory once for a newer roster when it does not; otherwise it refuses the responder (`responder_not_serving`) without sending anything to it. When its roster is fresh, it refuses a responder whose roster id is `coordinator` in the same way at once, without asking for a newer roster ([The hello](#the-hello)); a roster past the bound is refreshed first, as before any hello, and one still past it is `client_roster_stale`. One client holds sessions with one responder: a caller with sessions to the coordinator and to a gateway holds a client for each, and two of its identity's `sessions_per_identity`.
3. It sends the hello and checks the accept under its roster. An accept signed under a newer roster than the client's, or a hello refused as `stale_epoch`, makes it catch up through the directory and shake hands once more. A finish answered `session_unknown`, as when the coordinator restarted between the accept and the finish, makes it shake hands once more too.

A session it does not open is logged as `session_refused` (`service`, `reason`).

It then carries one request at a time, in the order they were made, and logs `session_opened` (`session_id`, `responder`, `service`, `roster_version`, `epoch`, `clock_offset_seconds`, `clock_offset_bound_seconds`, the clock offset the handshake showed and how far either way it may be: [time.md](time.md#sessions)) and `session_closed` (`session_id`, `responder`, `service`, `reason`). `service` is `coordinator`, or `model` for a session with a model gateway. The client opens a new session once and sends the request again when the coordinator answers the request frame in one of these ways, and in no other:

- it refuses it as `session_unknown`, as after it restarts;
- it refuses it as `frame_refused` or `frame_rejected`, or for a reason of [Opening a frame](#opening-a-frame) (`malformed_frame`, `wrong_session`, `unexpected_frame_type`, `counter_out_of_order`, `frame_unseal_failed`, `invalid_padding`, `invalid_message`);
- it answers with a `close` that opens (`peer_closed`);
- it answers with a frame that does not open here (`frame_rejected`).

What the client sends again is the same bytes, so a signed request is never carried out twice: the coordinator records each signed request it accepts against replay and answers an exact repeat as [Over the API](#over-the-api) says. That holds when the first copy did run, as when someone on the frame's path delivered a copy of it first, which the coordinator carried out, and the client's own frame was refused as out of order. A read sent again may run twice, which changes nothing but is charged to the client's request budget twice. A request sent again after its frame left and then refused, `replayed` or for any other reason but `roster_changed`, is reported as `outcome_unknown`, not as refused. The coordinator checks the second copy again in full, so its refusal can follow a first copy that ran and spent the budget or the standing the second is refused for, and the first copy's answer did not come back. A `roster_changed` refusal is made before anything of the request is recorded, so it is answered as it is, and its caller may send the same bytes again. Running a command again signs a new request, which the coordinator carries out as a new one.

A second failure is reported. Any other refusal ends the session and is reported without sending the request again. A client made to leave every resend to its caller, as a worker's is ([worker.md](worker.md#sessions)), sends nothing again: the session ends in the same ways, and the failure is reported as a second one would be. A session that ended here before the request was sealed, as at its frame limit, is replaced by a new one in the same way.

A request answered with no frame, or with no answer, may have been carried out, so it is not sent again. Once a request frame has left the client, any failure without an authenticated response back, a failed second attempt included, is reported as `outcome_unknown` with the failure behind it: nothing outside the session, which a relay could forge, says whether the request ran. A failure before any request frame left keeps its own reason, such as `coordinator_unreachable`. A request frame counts as not having left when the carrier says so: it throws `RequestNotSent`, which the library's carrier does when the connection was refused (`cannotConnectToHost`) or the host could not be resolved (`cannotFindHost`, `dnsLookupFailed`). Any other failure of the carrier, a timeout included since a connect timeout and a response timeout are the same error, may have followed bytes that left, and is `outcome_unknown`. The session is ended either way, since its sender counter has moved on, but a request that was not sent may be sent again in a new session. A frame that left before a failed second attempt still makes that failure an `outcome_unknown`.

Before each request the client first refreshes its roster through the directory if it is past the freshness bound; one still past it ends the session (`client_roster_stale`), since the client cannot tell whether the responder was revoked since. It then compares the responder's roster entry and the epoch with those it checked the accept under, and checks that its roster still lists the responder as holding the service's permission now. On any change it sends `close` and opens a new session (`roster_entry_changed`, `epoch_changed`, `responder_not_routing`, or `responder_not_serving` for a routed service). How soon a revocation ends the client's session is therefore how soon the client holds the roster that says so: at the latest, once the checkpoint it holds is past the freshness bound and the directory serves the newer roster. At exit it sends `close`.

A worker's client is the exception to ending the session for a stale roster ([worker.md](worker.md#sessions)). With its roster still past the bound it keeps the session it holds, checked against the roster it holds as above, until the session ends for another reason or is older than the worker's own maximum age for it, and opens no new one until its roster is fresh again. Once the session is older than that, the worker ends it (`client_session_aged`). A stalled checkpoint must not stall the fleet's work in progress, and what the worker risks is bounded: the session was authenticated under a roster fresh when it opened, and lasts no longer than that age, which the worker times from its hello on its own monotonic clock. The worker keeps the bound itself, since a coordinator that a newer roster revoked, one the worker cannot learn of while its roster is stale, need not keep its maximum session age. By default the bound is 12 hours, the most a coordinator's maximum session age can be. With its roster fresh, the worker leaves the session's age to the coordinator.

#### Reopening before the maximum age

A client reopens its session a little before the maximum age the accept stated (`max_age_seconds`, [The accept](#the-accept)), so it sends no request on a session the coordinator is about to end:

- **Before each request**, ahead of the roster checks above, a client whose session has less than its reopen margin left of that age closes it, sending `close` and waiting for its answer, sent again when none comes back ([Ending](#ending)), then opens a new one and sends the request in it. The session ends as `expiring`, which the client logs in `session_closed` and a worker counts as `worker_session_reopens_total{reason="expiring"}`. It closes first, then opens: a worker holds two sessions and `sessions_per_identity` may be 2, so a third opened first would end one of its sessions to make room ([Roster changes](#roster-changes)), where closing first ends none.
- **The margin** is 30 s by default. A worker sets it with `session_reopen_margin_seconds`, 5 to 300 ([operations.md](../operations.md#worker-settings)); the command-line client and the TUI use the default, and their sessions are short and rarely reach it. It is capped at a tenth of the stated age, so a short session still gets most of its life: a 300 s session is reopened with 30 s left however large the margin. A stated age as low as 1 s is still safe: each request reopens its session at most once before it is sent.
- **The age** is measured from the accept, on the client's own monotonic clock, never against wall time: the engine's clients start it just after the accept passes its checks. That clock must keep counting while the device sleeps or the process is suspended, so a device that wakes after an hour does not take an old session for a young one. The engine's clients measure on Swift's `ContinuousClock`, which does on both of its platforms: on Darwin it reads `CLOCK_MONOTONIC_RAW`, which counts sleep as `mach_continuous_time` does (where `mach_absolute_time` stops), and on Linux `CLOCK_BOOTTIME`, which counts the time the system was suspended. A client that cannot be sure its clock counts sleep and suspension checks the remaining age, or simply reopens, on every resume from suspension. That is before the coordinator starts its own count, at the finish, so the client's measure runs ahead of the coordinator's, never behind it.
- **A worker's claim session** keeps a lead free beside the margin: the longest claim wait the worker asks for, `claim_wait_maximum_seconds`, so the session reopens early enough that a claim's longest wait fits in it, and no claim is outlasted by its session. A client given a lead of at least half the stated age drops it, so a short session is not reopened after almost every request.
- **A worker's idle claim session** is renewed the same way: while the worker claims nothing, before each wait of a heartbeat interval, it closes the claim session and opens a new one once less than the margin and the lead is left ([worker.md](worker.md#sessions)). It never does so while a request is waiting in the session for its answer: a claim waiting for work is never cut, and the next request checks before it is sent.
- **With its roster past the bound**, a worker still closes an expiring session first, and the new one cannot open until its roster is fresh again ([The client](#the-client)), so its control session, and its heartbeats with it, ends up to one margin before the coordinator would have ended it.
- **With no stated age**, as from a coordinator of an older release, the client closes nothing early and reopens only after a refusal, as above.

The coordinator still ends every session at its own maximum age, whatever the client does, so a client that reopens late, or not at all, costs only what it did before: one refused exchange, and a resend where the client resends.

The generated API client travels inside the session unchanged: its transport carries each request's method, path with its query, content type and body as a [request message](#messages), and the response message back as the response. How the hint, the handshake and the frames reach the coordinator is the client's carrier. The library's carrier sends them with the generated API client, over HTTP to a loopback address of this Mac, and takes a refusal's `reason` only when it is 1 to 64 lowercase letters, digits and underscores starting with a letter, and `unrecognized_reason` otherwise.

## Routed sessions

Status: the initiator, the responder and the client are built, and so is a responder's session table for a routed service: the model gateway's, which answers the audience of its own roster id ([gateway.md](gateway.md#sessions)); the coordinator's part, below, is built too, its side of the gateway's link included ([link.md](link.md)). The gateway dials the link once it serves, and its routed sessions reach it over that link ([operations.md](../operations.md#gateway-links)). A routed hello to a responder whose roster id is `coordinator` would be addressed to `coordinator` too, so initiators and clients refuse to open one, and such a responder cannot be reached as a routed responder ([The hello](#the-hello)). What is decided is on #50: the model gateway [proposal](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8018829421) and its [acceptance](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8037033943), its [limits](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8018852685) as [corrected](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8018872726), the [decisions on the questions it left open](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8109206578), and the [questions after those](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8129900740) as [accepted](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8188185110).

A routed session's responder is a fleet node other than the coordinator that holds a serving permission: today a model gateway, holding `node.model.serve`. The initiator sends the hello and every frame to the coordinator, as for any session, and the coordinator forwards each to the responder unchanged, over a link the responder holds to it.

- **Audience.** The hello and the finish carry the responder's roster id as their audience, in place of `coordinator`. The accept is signed by that responder and addressed to the initiator's roster id, as in any session. Frames, counters, padding, the contexts, the transcript and the bodies of the three messages are unchanged.
- **The service.** Nothing on the wire names it. The initiator chooses it when it opens the session, and the service sets the audience and the permission the initiator requires of the accept's signer: `node.route` for the coordinator, `node.model.serve` for a model gateway ([The accept](#the-accept)). Under production trust no identity may hold both ([roster.md](roster.md#identities)).
- **The responder** checks the hello, the finish and every frame as this page says, with a replay store of its own, and, as designed, not built, answers only its service's operations.
- **The client** names the responder for a routed service and asks for no hint ([The client](#the-client)). It takes a `session_unknown` from the coordinator on a routed session as the gateway's. The coordinator tells the gateway of each end it makes of a routed session, with the `ended` reasons `evicted` and `clock_reset` among those it sends ([link.md](link.md#ended)), and a routed session with nothing in flight survives its gateway's link dropping, answered `responder_unavailable` until the gateway links again, which its idle limit bounds. One with a frame in flight as the link drops ends, and that frame is answered `session_unknown` ([link.md](link.md#link-drops)).

The coordinator's part:

- **The hello.** Before it forwards a routed hello, unchanged, the coordinator runs every signed-object check under its own roster, with the named responder's id as the audience, then checks the hello's signer and body as a responder would, refusing a responder other than the audience `responder_mismatch`, and its public key, though it makes no key of its own. It refuses a routed hello addressed to its own roster id as `wrong_audience`: it answers its own sessions only as `coordinator`. It takes a verification slot, charges the hello's signer's handshake budget, and records the hello against replay. It checks that the responder is an active node holding the service's serving permission, or refuses `responder_not_serving` (403). For a hello through a relay it applies the relay marks: the initiator's `client` and the responder's `serve` ([Origin](#origin)). A responder that holds the permission but no link is `responder_unavailable` (503, with `Retry-After`).
- **The finish** is charged one unit of the hello's signer's handshake budget when it is forwarded, with no verification slot, since the coordinator cannot open it. It is charged only once it passes the rate and in-flight checks, so a finish refused by either is not charged, and sent again is charged once. Over the budget it is answered 429 `rate_limited`, with `Retry-After`, and is not forwarded. Its pending session is let go with no `ended`, and its initiator shakes hands again once the wait has passed.
- **What it keeps.** For each routed session: the initiator, the responder, the origin it opened on, and the counter each direction has reached, read from the cleartext headers. It holds no key and opens nothing. A counter moves only when the responder's answer shows the frame opened: a response frame, or the acknowledgment of a finish or a close. A frame whose counter has already passed is refused `frame_refused` without being forwarded. A frame that does not open moves no counter, so the genuine frame with the same counter still opens after it ([Opening a frame](#opening-a-frame)). The coordinator keeps no frame's bytes: it forwards each frame it takes to the link at once. While a frame is in flight it refuses every other frame `frame_refused`, except a `close`, which it forwards at once. A session may have two closes out at once, a close and one copy of it sent again; a third is refused `frame_refused` until one is answered.
- **Answers.** The coordinator passes back the responder's accept, and its answer to each frame, unchanged: a response or close frame, which must carry the session's id and the counter its direction reached, or the acknowledgment of a finish or a close. A Problem the responder answers with is passed back with its status, re-encoded with only its `reason` and `detail`. The link carries no header, so it gets `Retry-After` 5 with a 503 and none with any other status. Anything else is answered `responder_unavailable` for a hello, as is a hello the link does not answer within `link_exchange_seconds` or drops. A frame the link answers with anything else, a Problem over 64 KiB included ([link.md](link.md#size)), or does not answer within `link_exchange_seconds`, ends its session as `answer_lost`, told to the responder, and a frame in flight on a link that drops or is replaced ends its session too, with nothing told. Either frame is answered `session_unknown`, since the responder may have opened it ([link.md](link.md#link-drops)). An answer that comes later is ignored. A routed hello the responder refused ends nothing at the coordinator but the hello itself. The coordinator records a routed hello against replay before it forwards it, so after any later refusal, the responder's included, the initiator sends a newly signed hello. A responder's `ended` ends its session at the coordinator, and so do these answers, which reach the initiator all the same:
  - the responder's close;
  - a 200 that answers a `close`;
  - a `session_unknown`, as from a responder that restarted.

  Each frees the initiator's place under `sessions_per_identity` at once ([link.md](link.md#ended)).
- **Sending a frame again.** A frame the coordinator refused `frame_refused` over the rate, or while an exchange was in flight, never reached the responder. Only those refusals promise that the same bytes are safe to send again: the initiator's counter has not run ahead of the session's, so the initiator may send them again, later. The answer does not say which check failed, as for any frame refused before it opened ([Over the API](#over-the-api)), and a frame refused for its counter is refused again and changes nothing. A frame answered `responder_unavailable` never opened either, since its responder held no link, the link did not take it, or the responder had no place for it ([link.md](link.md#limits)). The shipped `SessionClient` does not resend after a frame refusal: it ends the session on `frame_refused` and opens a new one. A `close` the initiator seals after such a frame, n, carries n+1, which the coordinator takes only while frame n is in flight. So the initiator gets frame n through first, and junk frames can keep delaying that.
- **Limits.** Routed sessions count in the coordinator's session totals, and in `sessions_per_identity` against their initiator, together with its sessions with the coordinator. One exchange is in flight per session, as both the coordinator and the responder enforce. The coordinator applies its idle and maximum ages and tells the responder when they pass, and the responder applies its own. The handshake budget and the verification cap are charged at the coordinator, then again at the responder. The per-identity request budget is not charged at the coordinator, which cannot see requests; the responder charges its own on every request it opens. The coordinator forwards at most `routed_frames_per_second` frames a second for each session, 16 by default, and refuses any past that `frame_refused`. Every frame it admits counts toward the rate, closes included, whether or not it then opens. The rate counts in fixed one-second windows of the coordinator's monotonic clock, so a burst across the boundary of two can reach twice the rate. At most 32 MiB is queued on a link; past that, new frames are refused at the coordinator. Since a `close` is forwarded even while an exchange is in flight, a device can end its session unless the session is over the rate, and then it sends the same `close` again a second later.
- **What a routed session cannot defend against.** Any party on its path can drop or delay its frames: a relay, the coordinator, or whoever holds the link. A session reaches its responder only as far as they carry it. A party on the path that sees the session id can also send frames for it, which take the exchange in flight or the session's rate, and so delay it as dropping its frames would; the initiator sends what was refused again. Kept up for `session_idle_seconds`, such frames end the session at its idle limit, since no frame of it opens meanwhile. None of them can make a frame open or forge one, and a session whose frames stop coming ends at its idle limit.
- **The link.** The responder dials the coordinator and holds one long-lived link for its identity, opened with a signed `gateway-sign-in`, with up to 64 exchanges in flight by default, settable from 8 to 1024. A newer sign-in replaces the link held. Its hellos in flight are answered `responder_unavailable`, a session with a frame in flight on it ends ([link.md](link.md#link-drops)), and every other session survives. The link carries no authority: every routed message on it is sealed to the session's keys or is a handshake object that authenticates itself, so whoever holds it can drop or delay, never forge an accept or open a frame.
- **Origin.** A routed session keeps the origin it opened on. The coordinator passes the origin to the responder as one unsigned byte with each forwarded hello, which the responder uses only to keep the session on its origin and for metrics, never for authority.
- **Liveness.** No routed session is evidence of liveness ([Liveness](#liveness)).

## Test vectors

[`spec/vectors/session.json`](../../spec/vectors/session.json) holds:

- the development key and the rosters, accepted in order under development trust; the last is both parties' roster;
- `now`, the initiator's and responder's roster ids, and the 32-byte X-Wing seeds of Ki and Kr;
- the `handshake`: the names of its hello, accept and finish, with the session id's text form and the hello hash, accept hash, transcript hash and both `info` strings in hex;
- an `objects` map of base64 objects and frames;
- the cases.

Each case has a `side`, which says what its steps are given to:

| Side | Steps |
|---|---|
| `hello` | Hellos, checked by the responder with a replay store of the case's own |
| `accept` | Accepts, checked by the initiator that sent the case's `hello` (the handshake's when none is named) with Ki |
| `finish` | Frames, given to the pending session of the handshake's hello and accept, holding Kr |
| `requests` | Frames, given to the responder's session once the handshake's finish opened it; each request opened is answered before the next step |
| `responses` | Frames, given to the initiator's session once it checked the handshake's accept, with a request in flight before each step |

A case may also name its `service`: `coordinator` when absent, or `model`, which gives the hello and the finish the responder's roster id as their audience and has the initiator require `node.model.serve` of the accept's signer. A `hello` case's `responder`, when given, is the roster id of the responder that checks its steps in place of the file's. A `finish` case may name its `hello` and `accept`, which are then its pending session's in place of the handshake's; its accept was made with Kr too. A case's `roster`, when given, is accepted after the file's rosters and is then both parties' roster for the case. `service` and `roster` appear only on `hello`, `accept` and `finish` cases, `responder` only on `hello` cases and `accept` only on `finish` cases; a reader refuses a case that names one elsewhere, as nothing would check it. Every routed case names `roster-3`, which writes out the built-in `model-gateway` role and binds it alone to `linux-1`, the gateway of the routed cases; the file's own rosters are as they were.

Each step expects `accepted`, `opened` (with the message's encoding in hex and its fields), `closed`, `ended` when the session had already ended, or a reason above. An accepted accept also gives `max_age_seconds`, the maximum age the initiator reads from it, when it states one. A step of a `requests` or `responses` case whose frame opens in that side's context at the frame's counter, whatever the step expects, gives `plaintext_sha256`, the SHA-256 of the frame's plaintext with its padding, in hex. One whose frame does not open there but would with one other type in its header, as `request-retyped-as-close`'s would as a request, gives `opens_as`, that type (`finish`, `request`, `response` or `close`), and `plaintext_sha256` for what it then opens to. No other step has either. A step whose frame's ciphertext is fixed rather than sealed, as `close-forged`'s 1040 bytes of `0x5A` are, gives `ciphertext_sha256`, the SHA-256 of that ciphertext, in hex. So a frame given in place of another refused alike shows whenever either step holds one of these. Signing and encapsulation are randomized, so an implementation is checked by verifying and opening these, never by comparing what it makes; the `info` strings, hashes and message encodings are deterministic. The cases cover each refusal of the hello, the accept and the finish, the finish frame's counter, encapsulation and padding included; an accept with a member the initiator does not know, which it takes, one whose ignored member holds a 4000-digit integer, which it takes too, one with a member given twice and one missing a member, and ones whose ignored member is given twice, holds `1.5` or a nested `1e2`, or has a name outside ASCII; the handshake's accept, which states a maximum age, an accept that states 3600 and one that states none, each taken, and ones whose `max_age_seconds` is the string `"3600"`, `null`, `1.5`, 0 or 86,401, each refused; the handshake's accept for a hello signed under suite 2 (`suite_mismatch`), an accept by a responder whose roster entry is suspended (`signer_not_active`), and a second accept after one passed (`pending_ended`); an accept whose `hello_hash` is named `hello\u005fhash`, which it takes, and one whose `max_age_seconds`, named `max\u005fage\u005fseconds`, is `null`, refused as `unknown_field`; ones whose `hello_hash` is `null` or whose `public_key` is a number, and ones whose `public_key` is not canonical base64 ([signed-object.md](signed-object.md#conventions)): with an unused bit set, unpadded, with a line break, or URL-safe, each `malformed_body`; frames replayed, skipped, truncated, altered in the header or the tag, of another session or reflected, each followed by the frame that is next in order, which still opens; plaintexts of 1023 and 2047 bytes; on each side, nonzero padding and a payload that is no message, and a close that holds a payload, each of which opens and so ends the session; messages that open and break the rules, and so end it too: a request whose method is lowercase or whose path holds a space, and a response whose status is 99 or 600 or that has a body and no content type; a forged close; and a close each way. The routed cases, at the end of the file, cover a hello to `linux-1` for the model service, which it takes once and then refuses as `replayed`; at `linux-1`, a hello naming it but addressed to `coordinator`, a routed hello to another node, the handshake's hello (each `wrong_audience`), and a hello addressed to it that names another responder (`responder_mismatch`); the routed hello at the coordinator (`wrong_audience`); `linux-1`'s accept, taken, and accepts by a node that holds neither permission and by one that holds `node.route` alone (each `responder_not_serving`), by `linux-1` for a hello to the coordinator (`responder_not_routing`), and by another node than the one named (`responder_mismatch`); and the routed finish, which opens, a routed finish addressed to `coordinator`, and the handshake's finish addressed to `linux-1` (each `wrong_audience`). A second decoder written from this page alone checks the handshake, every frame the vectors expect opened or closed, and every `plaintext_sha256`, `opens_as` and `ciphertext_sha256`.

The X-Wing KEM behind Ki and Kr has vectors of its own, in [`spec/vectors/xwing.json`](../../spec/vectors/xwing.json) ([sealed-box.md](sealed-box.md#test-vectors)).

## Properties

The properties a formal model of the handshake and frames must show:

1. **Mutual authentication.** When the initiator's session opens, the responder it named, an active `node` holding the permission of the service it opened in the initiator's roster, signed an accept of that hello. When the responder's session opens, the identity that signed the hello signed the finish of the same transcript.
2. **Agreement.** Both open sessions agree on the session id, the hello, the accept, Ki, Kr and both contexts' keys.
3. **Secrecy.** Request and response payloads are known only to the two parties, as long as Ki and Kr stay with them. A party learns nothing from a frame it cannot open.
4. **Forward secrecy.** A later compromise of either identity key reveals nothing of an ended session's frames, since Ki and Kr are dropped.
5. **One use.** A hello opens at most one session at the responder, and a finish opens at most the pending session of its own hello.
6. **Order.** Each side opens exactly the other's frames, each once, in the order sealed. A frame repeated, reordered, reflected, altered or from another session is never opened, and refusing it changes nothing: the next frame in order still opens.
7. **Ending.** Only a party to the session can end it with a frame: a close, or a frame that opens and breaks the rules. A frame that does not open ends nothing. Once ended, a session opens and seals nothing more.
8. **Turns.** The initiator seals a request only after it opened the responder's response to its previous request, or, for its first request, the accept. A request frame that opens at the responder was therefore sealed after the responder sealed the response before it, or began the accept ([Liveness](#liveness)).
9. **Routing.** A coordinator on a routed session's path can drop, delay, reorder and replay what it forwards, as a relay can. It opens nothing, and it can make neither side open a session or a frame: it holds neither Ki nor Kr, and it is not the audience of the hello or the finish, as no initiator opens a routed service with a responder whose roster id is `coordinator` ([The hello](#the-hello)). One case remains: under development trust one identity may hold both `node.route` and `node.model.serve` ([roster.md](roster.md#identities)), so a routed hello to the coordinator's own roster id is addressed to the coordinator. A coordinator of this release refuses it as `wrong_audience`, as it answers only the audience `coordinator`; whether the coordinator must always refuse a hello addressed to its own roster id is open ([#50](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8129900740)). This follows from properties 1 to 7 ([Routed sessions](#routed-sessions)).
