# Links

Status: the `gateway-sign-in` object is implemented in `CerebryteProtocol` (`GatewaySignIn`, `GatewaySignInVerifier`), with test vectors in [`spec/vectors/gateway-sign-in.json`](../../spec/vectors/gateway-sign-in.json). So is the link's message codec (`LinkMessage`, with the constants in `Link` and `LinkCloseCode`), with test vectors in [`spec/vectors/link-frames.json`](../../spec/vectors/link-frames.json). The coordinator's side of the gateway link, the listener's, is built in `CerebryteCoordinator`: the upgrade, the sign-in, one link for each gateway, keeping it alive, its limits, the checks of a held link again, and forwarding routed sessions over it ([operations.md](../operations.md#gateway-links)). So is the gateway's side, the dialer's, in `CerebryteGateway`: dialing and signing in, one link at a time, answering the routed sessions it is sent, keeping the link alive, and dialing again however it ends ([operations.md](../operations.md#gateway-log)). The link's design is decided ([the gateway decisions](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8109206578), [the link's wire details](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8128195818), [the details they left open](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8129023817), [the questions after those](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8129900740) as [accepted](https://github.com/diamondgate/cerebryte/issues/50#issuecomment-8188185110)).

A link is one long-lived connection that carries many routed sessions at once ([session.md](session.md)). It has two roles:

- **The listener** forwards. It holds each routed session's cleartext state, and sends the dialer the handshake messages and frames that initiators send it.
- **The dialer** answers. It ends the sessions it is sent, and needs no listener of its own.

A model gateway dials the coordinator: the gateway is the dialer and the coordinator the listener. The coordinator's link to a fleet's relay is to share this page's framing with the roles turned, the coordinator as the dialer and the relay as the listener; its sign-in is the `relay-sign-in`, and that link is not specified yet.

## Authority

A link carries no authority. It is an exception to the rule that, once the coordinator listens beyond loopback, everything travels inside a session, under these rules:

- The listener forwards routed hellos, accepts and frames on it, each of which authenticates itself, and acts on nothing else the link carries.
- The gateway link runs over the coordinator's plain-HTTP listener. A captured sign-in, a message injected on the path, or a party who takes over the link's connection after the sign-in costs availability only. A refusal injected on the path for a reason only a change to the dialer mends holds the link down until the dialer dials again, at most the gateway's `link_retry_stopped_seconds` ([operations.md](../operations.md#gateway-settings)); a party that stays on the path can keep it down for as long as it stays, the availability the link already gives up. Every routed message on the link is sealed to its session's keys or is a handshake object that authenticates itself, so whoever holds the link can drop or delay, never forge an accept or open a frame.

The responder still checks everything it is sent again, with a replay store of its own.

## Transport

The link is a WebSocket ([RFC 6455](https://www.rfc-editor.org/rfc/rfc6455)); the gateway link's is on the coordinator's plain-HTTP listener. Once upgraded, the connection carries no HTTP requests, so the listener's idle bound and request read deadline, which work on HTTP request parts, do not apply to it, and `ping` keeps it alive. Common reverse proxies and tunnels pass WebSocket; some close a connection that carries no data for a while (nginx after 60 s by default), so pings must come more often than that.

- **The upgrade.** The gateway link's path is `/gateway/link`. The subprotocol `cerebryte-link.v1` is required.
- **Messages.** Every WebSocket message is binary, and carries exactly one link message. A WebSocket message may be fragmented, but once reassembled it is still held to the [size limit](#size).
- **Keeping alive.** Each side sends a `ping` once 20 s pass with no message from the other side, and closes the link with `1000` after 60 s with none. Neither applies before the sign-in passes: the dialer sends no `ping` until then ([Messages](#messages)), and the listener may take up to twice `link_sign_in_seconds` to answer the sign-in ([The sign-in](#the-sign-in)), so the dialer waits up to 75 s for that answer before it closes the link. Silence is not a protocol error, and either side may simply connect again; a silent peer seldom reads the close, so its code is for logs. 20 s is well inside nginx's 60 s default.

A link closes with one of these WebSocket close codes:

| Code | When |
|---|---|
| `1000` | A normal close: the link a newer sign-in replaces, closed with the reason text `replaced` so a dialer can tell two processes signing in as one identity ([Limits](#limits)); a link silent for 60 s; or a side that stops |
| `1002` | A protocol error: a message that breaks the framing ([Refusals](#refusals)) |
| `1003` | A text WebSocket message |
| `1008` | A refused sign-in, or a permission the dialer has lost |
| `1008`, sent by the dialer | A listener that keeps sending while the dialer's answers to it go unwritten ([Limits](#limits)) |
| `1009` | A message over the size limit |

A side answers the other's close with the same code, as WebSocket asks, or with `1002` when that close carries a code no endpoint may send ([RFC 6455 §7.4](https://www.rfc-editor.org/rfc/rfc6455#section-7.4)): one outside `1000`–`1003`, `1007`–`1014` (the RFC's and those since registered with [IANA](https://www.iana.org/assignments/websocket/websocket.xhtml#close-code-number)) and `3000`–`4999`, or a one-byte payload.

## Messages

The dialer's first message is its sign-in ([The sign-in](#the-sign-in)). The listener sends nothing until the sign-in passes, not even a WebSocket pong, so the dialer must not ping, by WebSocket or with the link's `ping`, before its sign-in passes: a WebSocket ping goes unanswered, and any other message closes the link with `1002`. Every message, the sign-in included, is:

```
Message =
  u8  Kind
  u64 RequestID
  Payload              the rest of the message
```

Integers are big-endian, and `short(x)` is a `u8` byte count and then the bytes of `x`, as in [signed-object.md](signed-object.md#conventions). The header is 9 bytes. Any kind not in this table is a protocol error.

| Kind | Name | Sent by | Request id | Payload | Answered by |
|---|---|---|---|---|---|
| 0 | the sign-in | the dialer, first | 0 | the `gateway-sign-in` object, as signed | the sign-in's answer |
| 0 | the sign-in's answer | the listener | 0 | `Reply`: 200 with no body, or the refusal's Problem | |
| 1 | `hello` | the listener | a new exchange's | `Hello` | an `accept` |
| 2 | `accept` | the dialer | the hello's | `Reply` | |
| 3 | `frame` | the listener | a new exchange's | a routed finish, frame or close, as received | an `answer` |
| 4 | `answer` | the dialer | the frame's | `Reply` | |
| 5 | `ended` | either side | that of the hello that opened the session | `Ended` | nothing |
| 6 | `ping` | either side | its sender's ping counter, or for an echo the asking ping's | `Ping` | an echo, for an ask |

Kind 0 and request id 0 are valid only for the sign-in and its answer. A kind 0 message reads by its sender: the dialer's holds a sign-in, the listener's its answer. A kind from the side that does not send it, such as a `hello` or a `frame` from the dialer, or an `accept` or an `answer` from the listener, is a protocol error. The codec reads every kind from either side, and the link enforces which side sends it. The payloads are:

```
Reply =
  u16 Status
  Body                 the rest of the payload

Hello =
  u8  Origin           1 = direct, 2 = relay
  SessionHello         the rest of the payload: the routed session-hello, as received

Ended =
  SessionID            16 bytes
  short(Reason)        a token

Ping =
  u8  Flag             0 = ask, 1 = echo
```

A sign-in, a session-hello, a frame and a body are carried as they are. The link does not check them, and an empty one is framed as any other. Whoever acts on one checks it: the listener verifies the sign-in, the dialer the hello or the frame, and each refuses what fails with a Problem.

### Request ids

The listener assigns the request id of every exchange: one per hello and one per frame. Ids start at 1 and increase strictly, and an id is never used twice on a link. A hello or frame whose id does not increase on its link is a protocol error, and the dialer closes the link with `1002`. The dialer's `accept` or `answer` carries the id of the message it answers. A frame names its session in the session frame it carries, so a frame's request id says nothing about which session it belongs to.

### Replies

An `accept` or an `answer` holds the status and body the HTTP operation would answer, `POST /sessions` for a hello and `POST /sessions/frames` for a frame: on success the accept or the response frame, 204 with no body for a `finish` or a `close`, and the Problem otherwise. The sign-in's answer is 200 with no body when the sign-in passes. On a refusal it holds the Problem, and the listener then closes the link with `1008`. A reply's status is a final HTTP status, 200 to 599; any other is a protocol error ([Refusals](#refusals)).

A reply carries no header, so a dialer's `Retry-After` is not carried. The listener passes a dialer's Problem back to the initiator with the listener's own `Retry-After` for its status: 5 seconds for a 503, and none for any other status ([session.md](session.md#routed-sessions)).

### Origin

The origin byte says which of the listener's origins the session opened on, `direct` (1) or `relay` (2) ([session.md](session.md#origin)). It is unsigned: the dialer uses it only to keep the session on its origin and for metrics, never for authority. A hello with any other origin is refused in its `accept` with 400 and the reason `invalid_body`: its framing is sound, but its origin is not an allowed value. The link stays open.

### `ended`

Either side sends an `ended` when it ends a routed session. It carries the request id of the hello that opened the session, and neither side answers it. Its reason is a token ([signed-object.md](signed-object.md#conventions)), one of these:

| Reason | Sent by | The session ended because |
|---|---|---|
| `peer_closed` | dialer | A `close` frame opened ([session.md](session.md#ending)) |
| `closed` | dialer | This side sealed a close, or its cryptographic library failed while sealing |
| `frame_rejected` | dialer | A frame opened and broke the rules of its padding or its message |
| `frame_limit` | dialer | 2^32 frames were sealed or opened in one direction |
| `idle` | either | It reached the idle limit |
| `aged` | either | It reached the session's age limit |
| `roster_changed` | either | The roster moved under the session, or the dialer lost the right to serve |
| `evicted` | listener | The listener ended it to make room for a newer hello of its initiator at `sessions_per_identity` ([session.md](session.md#roster-changes)) |
| `clock_reset` | listener | A reset of the listener's clock, which ends every session it holds ([time.md](time.md#quarantine)) |
| `answer_lost` | listener | The listener wrote a frame of it on a link that stayed up, and no answer it could pass on came within the listener's `link_exchange_seconds`: neither side can know whether the frame opened, so the session cannot go on ([Link drops](#link-drops)) |

The first four are the session spec's end names, and only the dialer sends them, since the listener never seals or opens a routed frame. An `ended` whose reason its sender's side does not send is a protocol error, as a kind from the wrong side is: the listener closes the link with `1002` for a dialer's `ended` of `evicted`, `clock_reset` or `answer_lost`, and the dialer does the same for a listener's `ended` of `peer_closed`, `closed`, `frame_rejected` or `frame_limit`. A receiver takes a reason it does not know as an end with no further meaning, from either side, so a later name does not break an older party. Beyond which side may send it, the reason is for logs and metrics only, and never changes what either side does.

The listener matches a dialer's `ended` by the session id alone, among the routed sessions it holds for that dialer. It ends the session, logged as `responder_ended` with the dialer's reason, answers `session_unknown` at once to a frame of it still waiting for its answer, and sends no `ended` back. It ignores an `ended` for a session it does not hold, or holds for another dialer, as for one that ended already, and closes nothing. A dialer that gets an `ended` for a session it does not hold ignores it too, closes nothing, and counts it. Neither side answers either case, since an `ended` and the end it crosses can be in flight at once.

A dialer that ends a session as a frame of it arrives sends that frame's `answer` before its `ended`. The listener does not wait for the `ended` to end its own copy of the session. A `close` answered 204 settles as any close that opened, and ends the listener's copy with it. These answers end it at once as well:

- a 200 that answers a `close`, for a session the dialer ended as the close arrived;
- a 200 that holds the dialer's own close;
- a `session_unknown` Problem.

The copy is logged as `responder_ended`, with `closed` or `session_unknown` as the dialer's reason, and the answer still reaches the initiator. The listener settles each answer as it reads it, before it reads the next message on the link, so an answer the dialer sent before its `ended` has settled its frame by then, and reaches the initiator whatever it holds, a response included. An `ended` that follows finds the session ended, or ends it then. An `ended` read before the answer ends the session first, and the answer then ends nothing more. Either way the session ends once.

### `ping`

A ping asks (0) or echoes (1). The side asked echoes with the asking ping's request id. Each side gives its asks ids from a counter of its own, never 0. Pings are not exchanges, and since the flag tells an ask from an echo, the two sides' ids are never confused. While a side cannot write, as when the other does not read, it echoes only the latest ask, as it answers only the latest WebSocket ping ([RFC 6455 §5.5.3](https://www.rfc-editor.org/rfc/rfc6455#section-5.5.3)), once it can write again. The listener also reads no more of the connection meanwhile, so a dialer cannot make it queue without bound. The dialer keeps reading while it cannot write, and may coalesce what it would send meanwhile, as those echoes: were both sides to stop reading, two large writes in opposite directions would each wait on the other for good.

### Size

A message is at most 4 259 849 bytes: the 9-byte header, one session frame's 4 MiB, and 64 KiB for a hello, an accept or a Problem. The largest session frame, 4 195 471 bytes ([session.md](session.md#frames)), fits. A larger message closes the link with `1009`, and is refused by its size before any of it is read. Until its sign-in passes, the listener takes no message longer than the largest sign-in, 9 007 bytes: the header and the largest `gateway-sign-in` its layout allows ([signed-object.md](signed-object.md#layout)), with 255-byte signer ids, a 1 KiB body and two signatures, its identity one and a presence one, which its checks refuse as `signers_not_authorized` (`GatewaySignIn.maximumCount` in Swift); a longer one closes the link with `1009`.

### Refusals

A receiver checks a message's size, then its header, then its payload, so a message over the size limit closes the link with `1009` whatever its kind. The origin refusal answers the hello. Each other refusal closes the link with `1002`, as a protocol error. Each is a message whose bytes are not the decided layout, which breaks the framing; a reason the receiver does not know is a token, and so is not one of them:

- a message shorter than the 9-byte header;
- a kind not in the table;
- kind 0 with a request id other than 0, or request id 0 on any other kind;
- a payload no message of its kind has: a hello with no origin byte, a `Reply` shorter than its status, an `ended` too short for its session id and reason length, or a ping of other than one byte;
- a `Reply` whose status is outside 200 to 599, which no final HTTP answer has;
- a sign-in's answer of 200 with a body;
- an `ended` whose reason runs past the payload, is not a token, or is followed by more bytes;
- a ping whose flag is neither 0 nor 1;
- a kind, or an `ended` of a reason, from the side that does not send it, which the link refuses ([`ended`](#ended)).

## Limits

- **One link per dialer.** A newer sign-in by the same identity replaces the link held for it. Newer means the sign-in that passes later at the listener, not the one with the later `issued_at`. The listener closes the old link with `1000`, and answers the hellos in flight on it `responder_unavailable`. A session with a frame in flight on the old link ends, as [Link drops](#link-drops) says; every other session survives, and its later frames reach it over the new link.
- **Exchanges in flight.** At most 64 per link, a listener setting from 8 to 1024. A `hello` waiting for its `accept`, or a `frame` for its `answer`, is in flight. A routed hello that finds every one of its link's exchanges in flight is answered 503 `responder_unavailable`. The dialer cannot learn the listener's setting, and the two count differently: the listener stops counting an exchange whose answer it stopped waiting for, while the dialer counts one until its answer is written. So the dialer holds a limit of its own, of the same name and range, best set at least as high as the listener's, and answers at once a `hello` or `frame` that finds every place under it taken, with 503 `responder_unavailable` and nothing done. The listener passes that back as any Problem ([Replies](#replies)): a hello so answered was never held, and a frame so answered never opened, so its initiator may send the same bytes again ([session.md](session.md#routed-sessions)). Neither side closes the link for it. The answers the dialer gives at once are bounded too: while 1,024 of them, the most exchanges any listener may hold in flight, are unwritten, as when the listener does not read them, the dialer closes the link with `1008` at the next `hello` or `frame` it would answer at once, and dials again as it does after any link it loses.
- **Bytes queued.** At most 32 MiB queued on a link, a listener setting from 8 MiB to 512 MiB. Past it, the listener refuses new frames itself.
- **Budgets.** Nothing on a link is charged to a per-identity request budget. Routed sessions count in the listener's session totals.
- **Roster changes.** Each time the listener adopts a roster, and on each sweep, it ends every routed session whose dialer's roster entry is not the one its hello was checked under, as when a binding is taken away, the dialer is revoked, or it is given a new identity key, as `roster_entry_changed`, or whose dialer may no longer serve, as `responder_not_serving`, whether a link is held for the dialer or not, each told as `roster_changed` on the link held then, if any. It then checks every link it holds again. If the dialer no longer holds `node.model.serve`, is suspended or revoked, or is now named in `vault_nodes`, the listener ends the link's sessions and closes the link with `1008`, as it does once the roster gives the dialer a new identity key, since the link was signed in with the old one. That close ends only the sessions opened under the dialer's old roster entry, never one opened over a link signed in with its new key. A new epoch alone closes nothing. The check is the sign-in's own checks of its signer, run again on the adopted roster at the listener's clock, in whole seconds: in Swift, `GatewaySignInVerifier.recheck`, a pure function of the held sign-in, the roster and the time. It gives the last second the dialer may now serve, which a roster may move earlier or later, or the reason it may not, in this order: `unknown_signer` once the roster no longer lists it, `signer_not_active` once it is suspended or revoked, `signer_expired`, `wrong_identity_kind`, `vault_node_serves`, then `permission_not_granted` or `binding_expired`. It compares no epoch. The same holds once the dialer's binding of `node.model.serve` expires, or the dialer itself does ([The sign-in](#the-sign-in)): the listener ends the link's sessions and closes it with `1008`. A dialer that may no longer serve keeps no sessions it can no longer answer. A replaced link differs: there the same dialer still holds the permission, so its sessions survive.

## Link drops

An exchange written on a link and left unanswered may have been acted on at the other end. A frame may have opened there, which moved the counter of its direction, so neither side can tell which counter the session is at. Such a session cannot go on, and both sides end it. This rule is normative for both roles.

- **Expiry, with the link up.** The listener waits `link_exchange_seconds` for a frame's answer. It then ends the frame's session as `answer_lost`, sends an `ended` with that reason, and answers the frame `session_unknown`. An answer it cannot pass on, being neither the session's next frame, nor the acknowledgment of a finish or a close, nor a well-formed Problem, leaves the frame's outcome unknown in the same way and ends the session the same way. Only the listener sends `answer_lost`. A later frame of the session gets the same answer. The dialer ends its copy on the `ended`. An answer that comes later finds no exchange in flight and is ignored.
- **A link that drops or is replaced.** Each end ends every routed session that had an exchange written and unanswered on that link. No message is needed or sent, and each logs the end under a reason of its own (the listener's is `link_closed`).
  - The listener ends each session with a frame it wrote and had no answer to, and answers those frames `session_unknown`. A hello in flight is refused `responder_unavailable`, and its session was never held.
  - The dialer ends each session whose frame or hello it had read on that link and had not finished writing the answer to.
  - A session with nothing in flight on the link survives, on both sides, and goes on over the dialer's next link.
- **Healing.** The two ends can disagree on whether an exchange was unanswered, as when the dialer finished writing an answer that the listener never read. Either way the next frame of the session is answered `session_unknown`, and the disagreement heals itself.
  - If the dialer ended the session and the listener did not, the listener forwards the frame, and the dialer answers `session_unknown`. The listener then ends its copy ([`ended`](#ended)).
  - If the listener ended the session and the dialer did not, the listener answers the frame `session_unknown` itself. The dialer's copy ends at its idle limit.
  - In both cases the initiator opens a new session. In the second, the dialer's copy may hold a place among the initiator's sessions there until its idle limit or an eviction ends it.
- **Ends the dialer does not tell.** The dialer sends no `ended` for a session its own `sessions_per_identity` ends to make room, since `evicted` is the listener's, nor for any it ends as it stops, when it closes the link with `1000`. The next frame of such a session is answered `session_unknown`, and the listener ends its copy, as above. Neither side sends an `ended` for a pending session that reaches its wait limit. A dialer that may no longer serve tells the end of each session it held, `roster_changed`, then closes the link with `1000`; when a session's own request finds it no longer serving, it tells that session's `ended` after the request's answer, and closes the link once the answer is written and the `ended` is queued ahead of the close, or, if the answer is not written by then, 5 s after it was handed to the link, that session's `ended` then untold, so a listener that stops reading does not hold the link open until its silence limit. Even so, the end of any other session whose `ended` waits behind an answer still in flight as the link closes is not told, including one whose answer was written just before the close. The listener keeps its copy of such a session until a frame of it reaches the dialer once it dials again, which answers `session_unknown`, until its own check of the roster ends it, or until its idle limit passes; meanwhile, with no link held, a frame of it is refused `responder_unavailable`. This fails closed: the dialer holds no keys for the session any more, so nothing can be opened in it.

## The sign-in

The gateway opens the link with a signed `gateway-sign-in`, in the manner of the relay's `relay-sign-in`, and holds no token state. It must arrive within `link_sign_in_seconds` of the upgrade, 10 by default, and be decided within as long again of its arrival; otherwise the listener closes the link with `1008`.

| Field | Value |
|---|---|
| Object type | `gateway-sign-in` |
| Audience | `coordinator` |
| Signer | The gateway: an active node holding `node.model.serve`, not named in `vault_nodes`, with its identity key and no presence signature |
| Lifetime | At most 120 seconds |
| Body | Strict I-JSON `{"service": "model"}`, at most 1 KiB (1024 bytes): `body_too_large` otherwise, before it is parsed |

`service` names the service the link serves, and only `model` is defined; its permission is `node.model.serve`. The body follows the signed-body rules of [roster.md](roster.md): I-JSON checked on the exact bytes, ASCII member names, integer numbers, no unknown member (`unknown_field`) and no missing one (`malformed_body`). A `service` that is not a string, `null` included, is `malformed_body`; any string but `model` is refused as `invalid_body`, the name for a well-formed body holding a value that is not allowed. Member names and values are compared with their escapes resolved, so `{"servic\u0065": "mod\u0065l"}` is the same body.

The listener checks a sign-in against its current roster in this order, and stops at the first failure. After the signed-object checks, the cheap checks that do not depend on the signer come before the roster lookups:

1. Every signed-object check, in the order of [signed-object.md](signed-object.md#verification). First the structure: the framing, the protocol version and the suite; the object type, which must be `gateway-sign-in` (`unexpected_object_type`); a presence signer other than the signer (`presence_signer_mismatch`); the signer's key (`unsupported_signer_reference`, `development_signer_not_accepted`, `roster_stale` or `unknown_signer`); the signatures (`invalid_signature`); and the body's digest (`body_digest_mismatch`). Then freshness: fleet, audience, `stale_epoch`, the lifetime, `not_yet_valid`, `expired` and replay. Then the signer in the roster: a newer roster version than the listener holds (`roster_stale`), and the signer's standing (`signer_not_active`, `signer_expired`).
2. It carries no presence signature (`signers_not_authorized`), as for a session hello.
3. The body: its size, strict I-JSON, then `service`.
4. The signer is a `node` (`wrong_identity_kind`).
5. The signer is not named in `vault_nodes` (`vault_node_serves`). A roster that grants a vault node `node.model.serve` is refused at load ([roster.md](roster.md#identities)); this check holds whatever the roster grants, so a vault node never signs in.
6. The signer holds `node.model.serve` now, through a live binding ([grants.md](grants.md#steps)): the evaluator's reason otherwise, `permission_not_granted` or `binding_expired`.

Then the sign-in is recorded against replay under (signer, unique id). A copy is refused as `replayed`, a copy with other signature bytes included, and never answered as a repeat, so a captured sign-in cannot be sent again to take the link over. A gateway that dials again signs a new sign-in, which passes as any other and replaces the link held, as [Limits](#limits) says.

A sign-in that passes names the identity that holds the link: its signer, with the epoch it was signed under, its unique id, and the last second it may serve: the latest expiry of its serving bindings, or its own expiry if that comes first, since a signer past its expiry holds no permission. It has no such second only when neither expires. A binding that expires between the check and the record is `binding_expired`, and a signer that does is `signer_expired`, each recording nothing. Once that second has passed, the listener ends the link's sessions and closes the link with `1008`, as for a roster that takes the permission away ([Limits](#limits)).

The reasons after the signed-object reasons:

| Reason | Refused when |
|---|---|
| the signed-object reasons | A check of step 1 fails |
| `signers_not_authorized` | It carries a presence signature |
| `body_too_large` | The body is over 1 KiB |
| `malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field` | The body is not strict I-JSON of the sign-in's shape |
| `invalid_body` | `service` is not `model` |
| `wrong_identity_kind` | The signer is not a node |
| `vault_node_serves` | The signer is named in `vault_nodes` |
| `permission_not_granted`, `binding_expired` | The signer does not hold `node.model.serve` now |

`responder_not_serving` stays the coordinator's answer to a routed hello for a responder that is not serving.

The listener answers a refusal with the status and Problem its API would answer, then closes the link with `1008`. Before any of the checks above, it refuses a sign-in for its own state, and after them it checks the sign-in again against a roster adopted meanwhile. These are all the refusals a dialer can get:

| Reason | Status | Refused when |
|---|---|---|
| `clock_behind`, `clock_unconfirmed`, `clock_quarantined` | 503 | The listener's clock refuses new work ([time.md](time.md#in-the-coordinator-and-the-worker)) |
| `roster_unavailable` | 503 | The listener holds no roster |
| `verification_busy` | 503 | Every one of the listener's checks of unauthenticated signatures is taken |
| `malformed`, `unsupported_protocol_version`, `protocol_version_below_floor`, `signer_list_mismatch`, `unknown_suite`, `suite_below_floor`, `unexpected_object_type`, `body_digest_mismatch`, `lifetime_too_long`, `not_yet_valid`, `expired` | 400 | A signed-object check of its structure or lifetime fails |
| `invalid_signature`, `unknown_signer`, `unsupported_signer_reference`, `development_signer_not_accepted`, `presence_signer_mismatch` | 401 | Its signer or signature does not verify; `invalid_signature` too when a roster adopted while it was checked gives its signer a new identity key |
| `wrong_fleet`, `wrong_audience`, `stale_epoch`, `signer_not_active`, `signer_expired` | 403 | It is for another fleet, audience or epoch, or its signer's standing does not let it serve |
| `replayed` | 409 | It was taken before |
| `roster_stale`, `replay_store_unavailable` | 503 | It names a roster newer than the listener's, or the replay store failed |
| `signers_not_authorized`, `wrong_identity_kind`, `vault_node_serves`, `permission_not_granted`, `binding_expired` | 403 | As the table above says |
| `body_too_large` | 413 | The body is over 1 KiB |
| `malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field`, `invalid_body` | 400 | As the table above says |

A refusal carries no `Retry-After`: the sign-in's answer is a status and a body. A dialer refused with a 503 waits before it dials again, as it chooses.

A sign-in checked under one roster while the listener adopts another is checked again against it as the link is held, as [Limits](#limits) says a held link is, and refused for what that check refuses. Once the listener adopts a roster that gives a dialer a new identity key, every routed session the dialer held under the old key is ended, whether its old link is still held, was dropped, or was replaced by a sign-in with the new key, each told as `roster_changed` on the link held then, if any: the sessions' accepts were signed with the key the roster no longer gives it ([Limits](#limits)).

A clock quarantine of the listener ([time.md](time.md#quarantine)) ends every routed session, each told as `clock_reset`, and keeps the links it holds: they are still checked again as [Limits](#limits) says, and a sign-in is refused for the clock's reason while its clock refuses new work.

## Test vectors

[`spec/vectors/gateway-sign-in.json`](../../spec/vectors/gateway-sign-in.json) holds a `verifier` block (fleet id, the audience, `now`, the limits, the console-only permissions, a genesis anchor with base64 public keys, and the names of the roster objects to accept in order against it), an `objects` map from name to base64 object, and a list of cases. Run each case at `now` with a fresh replay store, against the last roster, with its epoch as the highest seen. Each step names a sign-in and has an `expect` value: a sign-in that passes is recorded against replay and is `accepted`, with the hex `content_hash` and `serves_until`, the last second its signer serves in Unix seconds, or `null` when it serves without a limit; anything else is the reason it is refused for.

The cases cover an accepted sign-in, a copy and a mirrored copy refused as `replayed`, a second sign-in that passes too, each signer refusal (a presence signature, a device, a console, the vault node, a node without `node.model.serve`, an expired binding, a suspended or expired gateway), the body's members, values and size, the signed-object reasons a listener reaches, and the check order. The serving time has cases of its own: a serving binding that expires; a signer that expires before its binding, or whose binding never does; the two expiring at once; two serving bindings, where the later counts, the signer's own expiry still capping it, and where one never expires; and a binding to a role that does not grant `node.model.serve`, which counts for nothing whether it outlasts the serving binding or expires while that never does. Regenerate the file with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write`, which leaves it as it is while its cases are unchanged and still verify.

[`spec/vectors/link-frames.json`](../../spec/vectors/link-frames.json) holds a `constants` block and a list of cases. The constants are the gateway link's path, the subprotocol, the ping and silence times in seconds, the header and largest message in bytes, the exchanges in flight (default, minimum and maximum), and the kinds, origins, ping flags, end reasons and close codes. Each case gives `sent_by`, `listener` or `dialer`, and a `message` in lowercase hex. A `zero_fill`, where present, is that many zero bytes after it, so that the largest messages need not be written out. Decode the message as sent by `sent_by`, and compare with `expect`:

- `decoded`: the message decodes to the fields in `decoded`, and those fields encode back to exactly its bytes. `kind` is the kind's name, `sign_in` for both kind 0 messages, and `request_id` is a decimal string, since a `u64` is past what a JSON number holds exactly. The other fields are those of the message's layout: `object` for a sign-in; `status` and `body` for a `Reply`; `origin` and `session_hello` for a hello; `frame`; `session_id` and `reason` for an `ended`; and `flag` for a ping. Bytes are hex, and the byte field that runs to the end of the message is followed by the same `zero_fill` zero bytes.
- `closed`: the receiver closes the link with `close_code`.
- `refused`: the receiver answers the hello with an `accept` of `status`, holding a Problem whose reason is `reason`, `invalid_body` in every such case, with request id `request_id`, and the link stays open.

The cases cover each kind and both kind 0 messages, each origin, ping flag and end reason, a reason no party knows yet and the longest reason, empty payloads the link carries as they are, the lowest and highest status of each `Reply` and a status just outside each end and 0, the largest request id, the largest message and one a byte over it, and each refusal. Each refusal is made with a message that is wrong in one respect only. A message over the size limit is refused by its size even when its kind is unknown. Which side sends a kind, or an `ended` of a reason, is the link's rule, not the codec's, so the vectors hold no case of either from the wrong side, and each end reason's case is sent by a side that sends it. The file holds no keys, so it is generated deterministically: regenerate it with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write`, and the tests fail until the file is what the generator writes.
