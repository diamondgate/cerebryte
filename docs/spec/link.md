# Links

Status: the `gateway-sign-in` object is implemented in `CerebryteProtocol` (`GatewaySignIn`, `GatewaySignInVerifier`), with test vectors in [`spec/vectors/gateway-sign-in.json`](../../spec/vectors/gateway-sign-in.json). No link is built yet. Its shape is decided: the sign-in first, the six message kinds and what each carries, the WebSocket transport and the limits. Its bytes are not: [Open questions](#open-questions) lists them, each with a recommendation awaiting decision. Of the sign-in, the object, its audience, lifetime and body and every signed-object check are decided; its other checks, their order and their reasons, marked below, are proposed in L12, awaiting decision, and are built as proposed.

A link is one long-lived connection that carries many routed sessions at once ([session.md](session.md)). It has two roles:

- **The listener** forwards. It holds each routed session's cleartext state, and sends the dialer the handshake messages and frames that initiators send it.
- **The dialer** answers. It ends the sessions it is sent, and needs no listener of its own.

A model gateway dials the coordinator: the gateway is the dialer and the coordinator the listener. The coordinator's link to a fleet's relay is to share this page's framing with the roles turned, the coordinator as the dialer and the relay as the listener; its sign-in is the `relay-sign-in`, and that link is not specified yet.

## Authority

A link carries no authority. It is an exception to the rule that, once the coordinator listens beyond loopback, everything travels inside a session, under these rules:

- The listener forwards routed hellos, accepts and frames on it, each of which authenticates itself, and acts on nothing else the link carries.
- The gateway link runs over the coordinator's plain-HTTP listener. A captured sign-in, a message injected on the path, or a party who takes over the link's connection after the sign-in costs availability only. Every routed message on the link is sealed to its session's keys or is a handshake object that authenticates itself, so whoever holds the link can drop or delay, never forge an accept or open a frame.

The responder still checks everything it is sent again, with a replay store of its own.

## Transport

The link is a WebSocket ([RFC 6455](https://www.rfc-editor.org/rfc/rfc6455)); the gateway link's is on the coordinator's plain-HTTP listener. Once upgraded, the connection carries no HTTP requests, so the listener's idle bound and request read deadline, which work on HTTP request parts, do not apply to it, and `ping` keeps it alive. Common reverse proxies and tunnels pass WebSocket; some close a connection that carries no data for a while (nginx after 60 s by default), so pings must come more often than that.

## Messages

The dialer's first message is its sign-in ([The sign-in](#the-sign-in)), as request id 0. The listener sends nothing until the sign-in passes. After it, every message is:

```
Message =
  u8  Kind
  u64 RequestID
  Payload
```

| Kind | Sent by | Payload | Answered by |
|---|---|---|---|
| `hello` | the listener | a routed `session-hello`, as received, and the session's origin as one unsigned byte | an `accept` with the same request id |
| `accept` | the dialer | the accept, or a Problem | |
| `frame` | the listener | a routed finish, frame or close, as received | an `answer` with the same request id |
| `answer` | the dialer | `u16 Status \|\| bytes` | |
| `ended` | either side | a session id and a reason, sent when that side ends a routed session (its ages, a roster change, a close) | |
| `ping` | either side | | echoed with the same request id |

The origin byte says which of the listener's origins the session opened on, `direct` or `relay` ([session.md](session.md#origin)). It is unsigned: the dialer uses it only to keep the session on its origin and for metrics, never for authority.

A message is at most one session frame, 4 195 471 bytes ([session.md](session.md#frames)), plus its header and a small margin.

## Limits

- **One link per dialer.** A newer sign-in by the same identity replaces the link held for it. Exchanges in flight on the old link are answered `responder_unavailable`, and the sessions they belong to survive.
- **Exchanges in flight.** At most 64 per link, a listener setting from 8 to 1024. A `hello` waiting for its `accept`, or a `frame` for its `answer`, is in flight.
- **Bytes queued.** At most 32 MiB queued on a link, a listener setting from 8 MiB to 512 MiB. Past it, the listener refuses new frames itself.
- **Budgets.** Nothing on a link is charged to a per-identity request budget. Routed sessions count in the listener's session totals.

## The sign-in

The gateway opens the link with a signed `gateway-sign-in`, in the manner of the relay's `relay-sign-in`, and holds no token state.

| Field | Value |
|---|---|
| Object type | `gateway-sign-in` |
| Audience | `coordinator` |
| Signer | The gateway: an active node holding `node.model.serve`, with its identity key. That it is not named in `vault_nodes`, and that no presence signature may follow, are proposed in L12, awaiting decision |
| Lifetime | At most 120 seconds |
| Body | Strict I-JSON `{"service": "model"}`. Proposed in L12, awaiting decision: at most 1 KiB (1024 bytes), `body_too_large` otherwise, before anything of it is read |

`service` names the service the link serves, and only `model` is defined; its permission is `node.model.serve`. The body follows the signed-body rules of [roster.md](roster.md): I-JSON checked on the exact bytes, ASCII member names, integer numbers, no unknown member (`unknown_field`) and no missing one (`malformed_body`). A `service` that is not a string, `null` included, is `malformed_body`; any string but `model` is refused, as `invalid_body` as proposed in L12. Member names and values are compared with their escapes resolved, so `{"servic\u0065": "mod\u0065l"}` is the same body.

The listener checks a sign-in against its current roster in this order, and stops at the first failure. Step 1 is decided; steps 2 to 6, their order and their reasons are proposed in L12, awaiting decision:

1. Every signed-object check ([signed-object.md](signed-object.md#verification)): signatures, fleet, audience, `stale_epoch`, the lifetime, `not_yet_valid`, `expired`, replay, then the signer's standing. The expected object type is `gateway-sign-in`.
2. It carries no presence signature (`signers_not_authorized`).
3. The body: its size, strict I-JSON, then `service`.
4. The signer is a `node` (`wrong_identity_kind`).
5. The signer is not named in `vault_nodes` (`vault_node_serves`). This refusal at sign-in is itself proposed in L12, awaiting decision. A roster that grants a vault node `node.model.serve` is refused at load ([roster.md](roster.md#identities)); this check holds whatever the roster grants, so a vault node never signs in.
6. The signer holds `node.model.serve` now, through a live binding ([grants.md](grants.md#steps)): the evaluator's reason otherwise, `permission_not_granted` or `binding_expired`.

Then the sign-in is recorded against replay under (signer, unique id). A copy is refused as `replayed`, a copy with other signature bytes included, and never answered as a repeat, so a captured sign-in cannot be sent again to take the link over. A gateway that dials again signs a new sign-in, which passes as any other and replaces the link held, as [Limits](#limits) says.

A sign-in that passes names the identity that holds the link: its signer, with the epoch it was signed under, its unique id, and the last second a serving binding lets it serve. A binding that expires between the check and the record is `binding_expired`, recording nothing. The listener drops the held link once that second has passed.

The reasons after the signed-object reasons are proposed in L12, awaiting decision:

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

## Test vectors

[`spec/vectors/gateway-sign-in.json`](../../spec/vectors/gateway-sign-in.json) holds a `verifier` block (fleet id, the audience, `now`, the limits, the console-only permissions, a genesis anchor with base64 public keys, and the names of the roster objects to accept in order against it), an `objects` map from name to base64 object, and a list of cases. Run each case at `now` with a fresh replay store, against the last roster, with its epoch as the highest seen. Each step names a sign-in and has an `expect` value: a sign-in that passes is recorded against replay and is `accepted`, with the hex `content_hash`; anything else is the reason it is refused for.

The cases cover an accepted sign-in, a copy and a mirrored copy refused as `replayed`, a second sign-in that passes too, each signer refusal (a presence signature, a device, a console, the vault node, a node without `node.model.serve`, an expired binding, a suspended or expired gateway), the body's members, values and size, the signed-object reasons a listener reaches, and the check order. Regenerate the file with `CEREBRYTE_WRITE_VECTORS=1 swift test --filter write`, which leaves it as it is while its cases are unchanged and still verify.

## Open questions

The framing above names each message and what it carries, but not yet its bytes. Each of these needs a decision before the link is built, and each has a recommendation awaiting it (L1 to L12):

- **Kind values.** The byte each of the six kinds takes, and what a message of any other kind does.
- **The sign-in's message.** Whether it is the bare signed object, or a message of the format above with request id 0, and then of which kind, since none of the six is a sign-in.
- **The sign-in's outcome.** How the listener reports a refused sign-in, and with which reason, and whether it acknowledges one that passed.
- **`hello`.** Where the origin byte sits, and the value of each origin.
- **`accept`.** How an accept is told from a Problem.
- **`answer`.** The statuses it may carry, and what its bytes are for each: a frame, a Problem, or nothing.
- **`ended`.** How the session id and reason are encoded, the reasons' names, and the request id it carries.
- **`ping`.** Its payload; how a side tells the echo of its own ping from a ping of the other side's that it must echo; and how often each side pings.
- **Request ids.** Who allocates them, whether one may be reused while in flight or after its answer, and whether they must increase.
- **Size.** The margin over a frame, as an exact maximum message size.
- **WebSocket.** The upgrade's path, any subprotocol, whether each link message travels as exactly one binary WebSocket message, the largest WebSocket frame and whether a message may be fragmented, and the close codes.
- **Replacement.** Whether a newer sign-in is the one that passes later, or the one with the later `issued_at`.
- **Roster changes.** What the listener does with a held link once its roster no longer lists the dialer as holding `node.model.serve`, or its epoch moves.
- **Sign-in refusals.** The checks, order and reasons marked in [The sign-in](#the-sign-in) as proposed in L12: the refusal of a vault node, of a presence signature and of another service, the 1 KiB cap, and the reasons each refusal takes.
