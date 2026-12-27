# Enrollment

Status: implemented as a library in `CerebryteEnrollment` (`EnrollmentAuthority` for the authority's side, `PendingEnrollment` for the device's), with test vectors in [`spec/vectors/enrollment-request.json`](../../spec/vectors/enrollment-request.json), [`spec/vectors/enrollment-fingerprint.json`](../../spec/vectors/enrollment-fingerprint.json) and [`spec/vectors/enrollment-response.json`](../../spec/vectors/enrollment-response.json). The coordinator routes enrollment messages ([Routing](#routing)). A worker and the coordinator itself enroll from a bundle, each holding its node key in the Secure Enclave unless told otherwise, through the device side in `CerebryteDeviceEnrollment` ([worker.md](worker.md#enrollment), [The coordinator](#the-coordinator)). An operator device enrolls as a client through the same device side, in the `CerebryteClient` library ([Operator devices](#operator-devices)), driven by `cerebryte enroll` ([cli.md](../cli.md#enrollment)). The development tooling is a development authority: `cerebryte-dev enrollment` issues tokens, for a node or an operator device (`--kind`), and approves requests with the development key ([Getting started](../getting-started.md#run-a-worker)). No tool yet approves as a vault node at the console: that path is built and tested in the library only, and its presence signature is not yet a Touch ID approval. Agents do not enroll yet.

Enrollment is how a device joins a fleet: a new node, an operator's laptop, an agent. The only way an identity enters a roster is an approved enrollment request. The **authority** is whoever signs rosters: in production the vault with its console, and in a development fleet the development key. The **device** creates its own keys and asks to be added. The coordinator only stores and forwards the messages. It can read none of them and decides nothing.

```mermaid
%%{init: {"sequence": {"diagramMarginX": 160}}}%%
sequenceDiagram
  participant O as Operator
  participant A as Authority
  participant C as Coordinator
  participant D as Device
  O->>A: issue a token for a grant
  A-->>O: one-line bundle
  A->>C: signed enrollment-prekey
  O->>D: bundle
  D->>C: read the authority key<br/>and enrollment-prekey
  D->>D: check both against the bundle,<br/>make keys, sign proofs
  D->>C: token id, request id<br/>and the sealed request
  C->>A: waiting requests
  A->>A: open and check it,<br/>spend the token
  A-->>O: the first two groups, the grant<br/>and each key's protection
  D-->>O: all four groups
  O->>A: type the last two groups<br/>from the device and approve
  A->>A: next roster and checkpoint
  A->>C: signed response,<br/>sealed to the reply key
  D->>C: fetch the response<br/>by request id
  D->>D: open it: the signer, the request,<br/>the trust and the checkpoint
  D->>C: signed directory requests<br/>until it holds the roster
  D->>D: verify the chain from the trust,<br/>the roster and the checkpoint, then adopt
```

Conventions (integers, `short`, `long`, tokens, `||`) are those of [signed-object.md](signed-object.md#conventions). No cryptography is first-party. Signatures are RFC 10073 composite signatures and boxes are [sealed boxes](sealed-box.md). Hashes are SHA-256, and tokens come from the system's secure random generator. All refusal reasons are stable strings, used as metric labels.

## Token

A token is 128 random bits, single use, open for 600 seconds from issue, through the 600th second. The authority keeps only its hash:

```
TokenHash = SHA-256(short("cerebryte/v1/enrollment/token") || Token)
TokenID   = the first 16 bytes of TokenHash
```

The token id is public: the coordinator learns it, and the device names it. The token itself travels only in the bundle and inside the sealed request.

A token is issued for a **grant**: everything the roster identity it adds will hold. That is the kind, a new id, the owner, the device class, labels, role bindings, capacity caps (on a node, and on no other kind), an optional expiry, whether the identity is a vault node, and optionally the id of the identity it replaces. A roster id is readable by others: every session hello shows it to anyone who can see the hello, a relay included, and every roster lists it, with the identity's owner, device class, labels and role bindings, in the clear to anyone who can see the traffic of a direct connection outside a session ([session.md](session.md)). So an id should tell nothing about the device, and its owner, device class and labels should hold nothing that may not be read there. In a development fleet, `cerebryte-dev enrollment random-id` draws a random id, to give both to the token's `--id` and to the device's `enroll`, and `enrollment token` without `--id` draws one itself. A random id is 16 characters, each drawn uniformly by the system's cryptographically secure generator from the 32 digits and lowercase letters but `i`, `l`, `o` and `u` (`0123456789abcdefghjkmnpqrstvwxyz`): 80 bits. An id that describes the device, such as `mac-1`, is for local development only. The authority issues a token under the chain it holds: every roster from the first. It refuses a chain that is not [whole](#approval) (`chain_not_held`). It refuses an id that any roster of the chain gives an identity or the [relay](roster.md#relay) (`id_reused`), as approval does. It records the version and content hash of the chain's head, the roster the token is issued under, and refuses a grant that does not fit that roster (`invalid_grant`), for any of these:

- an id that is not a token, or that has a `:` ([roster.md](roster.md#identities));
- an owner or device class that is not a token, or a label that is not a token or contains `*`;
- a role the roster does not define;
- caps missing their memory or CPU on a node, or present on another kind;
- a vault-node grant on a kind other than `node`;
- a superseded id that is not in the roster, or is the grant's own id;
- a superseded identity with a [relay mark](roster.md#relay) the grant cannot hold, by roster.md's rule for each use: `client` needs an `operator-device` or a `client-device`, `route` and `serve` a `node` that is not a vault node, and `push` a `node`. A supersede never drops a mark ([Replacement](#replacement)): one into a kind its marks are not allowed on is refused, as is a vault-node grant for an identity marked `route` or `serve`.

A grant that fits is then refused for an id of `development_key`, `development-key` or `other`, which no roster gives an identity (`reserved_name`, [roster.md](roster.md#reserved-ids)), and only then for an id a roster of the chain held (`id_reused`). An address hint that is not a token is refused too (`invalid_bundle`).

## Bundle

The bundle is one line of text that the operator carries from the authority to the device. It holds the token, so it is a secret until it is used.

```
cerebryte-enroll:<major>.<minor>:<fleet id>:<key hash>:<token>:<address hint>
```

| Field | Value |
|---|---|
| Version | The protocol version in canonical decimal: digits only, no leading zeros |
| Fleet id | The UUID in lowercase |
| Key hash | Unpadded base64url (RFC 4648 §5) of the SHA-256 of the authority's identity public key in its RFC 10073 encoding, 43 characters |
| Token | Unpadded base64url of the 16-byte token, 22 characters |
| Address hint | Where the device sends its request, such as `127.0.0.1:7600`: a token. It is the rest of the line, so it may hold colons |

A bundle parses only when it is exactly this layout: six fields, the scheme, nothing before or after (a reader trims what it reads first), lowercase fleet id, and base64url that decodes to exactly the right length and re-encodes to the same text, so unused low bits are zero. Anything else is `invalid_bundle`. A major version other than this engine's, or a minor version other than its own or the one before, is `unsupported_protocol_version`. A QR rendering of the same line comes with the first phone client.

## Authority key

Before it sends anything, the device reads the authority's identity public key and its `enrollment-prekey` from the coordinator. Both arrive unauthenticated, so the device checks them against the bundle. It holds no roster yet, so the bundle's key hash is its only trust.

An `enrollment-prekey` is a signed object ([signed-object.md](signed-object.md#enrollment-objects)):

| Field | Value |
|---|---|
| Signed by | The authority's identity key alone, as a vault node's roster id or as the development key |
| Audience | `enrollment` |
| Longest lifetime | 172 800 s |
| Body | Strict I-JSON: `public_key`, a 1216-byte X-Wing public key; and, from a vault node, `console` and `console_presence_key`, the console that approves enrollments and its presence public key |
| Prekey id | The object's unique id |

It is its own object type, so it never passes as a job-sealing `prekey`, nor the reverse. The authority signs it with a lifetime of 1 to 172 800 seconds (`invalid_lifetime`) and keeps the private key to open the requests sealed to it, until the object expires. An expired prekey opens nothing (`prekey_not_held`). An authority is set up with signers that fit the fleet trust: the development key under development trust, or a vault node with its console under production trust with a genesis anchor (`signer_not_authority`).

The device checks, in order:

| Check | Reason |
|---|---|
| The served key hashes to the bundle's key hash and parses | `authority_key_mismatch` |
| The object parses | the signed-object reason |
| One identity signature, no presence signature, by a roster id or the development key | `signers_not_authorized` |
| Every signed-object check except replay, under the served key, for the bundle's fleet. A signature that does not verify under that key is `authority_key_mismatch` | the signed-object reason |
| The body is strict I-JSON of this shape | the body reasons of [roster.md](roster.md) |
| From the development key, neither console field; from a vault node, both, with a console id that is a token and a presence key that parses and is not the authority's own key | `invalid_console` |
| `public_key` passes the prekey key checks of [sealed-box.md](sealed-box.md#prekeys) | `invalid_public_key` |

Nothing is recorded, and the development key is accepted here: the bundle names the exact key, so a development bundle can lead only to that development authority. The device's first roster is still checked under the trust the response carries ([Adoption](#adoption)).

## Request

The device creates its keys: an identity key, and optionally a presence key, each with the protection of each half recorded. It also creates a fresh X-Wing **reply key** and chooses a random 128-bit **request id**. Then it sends an envelope:

```
Envelope =
  u16 Version                 1
  TokenID                     16 bytes
  RequestID                   16 bytes
  long(Box)                   the request, sealed
```

An envelope is at most 65 536 bytes. The box has one recipient, the authority: its roster id, or `development-key`, with the `enrollment-prekey`'s id. It is bound ([sealed-box.md](sealed-box.md#binding)) to:

- the purpose `enrollment-request`;
- the bundle's fleet id;
- `.rosterKey(<the id the device asks for>)` in place of a signer;
- the request id in place of a unique id.

There is no signed object around the box, so the identity the token grants stands in as the signer. A request for another id does not open under the token's grant.

Inside the box:

```
Request =
  long(Claim)
  long(IdentityProof)
  long(PresenceProof)         exactly when the claim has a presence key
  u8 0 | u8 1 long(SupersededProof)
                              1 only when the claim names an identity it replaces

Claim =
  u16 Version                 1
  FleetID                     16 bytes
  AuthorityKeyHash            32 bytes: the bundle's
  RequestID                   16 bytes
  Token                       16 bytes
  short(Kind)                 an identity kind
  short(ID)                   the id asked for
  Key(IdentityKey)
  u8 0 | u8 1 Key(PresenceKey)
  long(ReplyKey)              1216-byte X-Wing public key
  u8 Confirmation             1 at the device's own console, 2 remotely (SSH, or no console session)
  u8 0 | u8 1 short(Supersedes)

Key =
  long(PublicKey)             RFC 10073 encoding
  u8 MLDSAStorage             1 hardware, 2 software
  u8 ECDSAStorage             1 hardware, 2 software
```

Each part parses exactly: no trailing bytes, and no value outside those listed.

### Proof of possession

Each new key signs the claim, and so does the key of an identity being replaced, if the device still holds it:

```
Proof = RFC 10073 Sign(key, u8 Role || SHA-256(Claim), "cerebryte/v1/enrollment/proof")
Role  = 1 identity key, 2 presence key, 3 the replaced identity's key
```

The context is outside the `cerebryte/v<major>/object/` space of signed objects ([signed-object.md](signed-object.md#signatures)), so a proof never verifies as an object signature. The claim covers the reply key, the confirmation, the request id and the superseded id, so the proofs cover them too.

### The authority's checks

The authority checks a request in this order and stops at the first failure. A request is spent once it proves it holds the token. Anyone who has seen the token id could send the refusals before that, so they do not spend it.

| Check | Reason | Spends the token |
|---|---|---|
| The chain given is [whole](#approval) | `chain_not_held` | no |
| The envelope parses | `invalid_request` | no |
| The authority's signer is one a box can be sealed to: a roster key or the development key, as for every authority the library creates, never a session certificate | `signer_not_authority` | no |
| A token with that id was issued | `no_open_token` | no |
| It is not spent | `token_used` | no |
| It has not expired | `token_expired` | no |
| No request with that id is held | `duplicate_request` | no |
| The identity the token replaces is still in the chain's head | `stale_grant` | no |
| The box parses and has exactly one recipient | `invalid_sealed_payload` | no |
| The box opens for the authority under the binding above, which names the token's id: a request made for any other id, such as a mistyped one, does not open (`payload_unseal_failed`) | the opening reasons of [sealed-box.md](sealed-box.md#opening) | no |
| The request and claim parse | `invalid_request` | no |
| The claim holds the token, and the envelope names that token's id | `token_mismatch` | no |
| The claim names this fleet, the authority's key hash and the envelope's request id | `request_mismatch` | yes |
| The claim's kind and id are the token's, and any superseded id is the token's | `grant_mismatch` | yes |
| The keys parse, the presence key is not the identity key, and the reply key passes the prekey key checks | `invalid_key` | yes |
| The identity and presence proofs verify | `invalid_proof` | yes |
| A replaced identity's proof, if present, verifies under that identity's key in the roster | `invalid_proof` | yes |

A request made for another id than the token's, such as one mistyped at the device, is refused at the box, so the id it asked for is never read: the development authority's refusal names the id the token is for instead, and says to issue a new token (`Refused:  <request id> (payload_unseal_failed; the token is for <id>; issue a new token)`). The mistyped request used up the coordinator's one slot for the token ([Routing](#routing)), and a refused request is never answered, so the same bundle sent again under the right id is `token_used`: the fix is a new token for the right id, enrolled from a fresh device state directory. The token stays single-use, even when the refusal did not spend it, and the coordinator's slot rules are the same after a refusal as before. The authority keeps the refusal in its [ledger](#ledger) and skips the same envelope when the coordinator offers it again, so each refused request is refused, and recorded, once. An accepted request spends the token and waits for approval. The authority shows the operator the first two groups of the [fingerprint](#fingerprint), the grant, each key's protection, whether the ceiling applies, and for a replacement whether it was "proven by the old key" or "old key unavailable".

## Fingerprint

Both sides compute 12 words. The device computes them from what it sent and the authority's keys it checked. The authority computes them from what it opened. The device shows all 12; the authority shows only the first two groups.

```
FingerprintInput =
  short("cerebryte/v1/enrollment/fingerprint")
  FleetID                     16 bytes
  long(AuthorityIdentityKey)
  u8 0 | u8 1 long(ConsolePresenceKey)      0 under the development key
  short(Kind)
  short(ID)
  long(IdentityKey)
  u8 0 | u8 1 long(PresenceKey)
```

The words are the first 132 bits of SHA-256(FingerprintInput), taken 11 bits at a time with the most significant first. Each 11-bit value is an index into the [BIP-39 English word list](https://github.com/bitcoin/bips/blob/master/bip-0039/english.txt), used under the MIT License, so each word is unique in its first four letters. The words are shown as four groups of three.

The reply key, the token and the request id are not in the input. The proofs and the box already bind them.

The operator compares the first two groups on the two screens, then types the **last two groups as the device shows them**: six words, 66 bits. The authority never shows or returns the last two groups, so they can only be typed from the device's screen, and it never logs, stores or returns the typed words. A stolen bundle lets an attacker send its own keys first. The authority then shows the attacker's words, and the real device shows other words. The attacker cannot predict the device's words, because the real request is sealed, and each try spends a token.

The words are secret until the request is answered, by approval, denial or refusal: they are shown on the two screens and nowhere else, and are never logged. A log line that a fingerprint is ready to compare, such as `enrollment_fingerprint_ready`, carries the request id, never the words. They are computed from public keys, so anyone who holds a pending claim, as the stored ledger does, can compute them too. That is harmless: the token was spent when the request was received, so knowing the words lets no one send another request under it, and they match only the keys already received. Keeping them off logs keeps the comparison on the two screens.

The typed text matches when it is exactly the last two groups' six words, in order, separated and surrounded by any whitespace: any run of Unicode scalars with the White_Space property, judged scalar by scalar, so a space carrying a combining mark is not whitespace. Only the letters `A` to `Z` fold to lowercase, and words are then compared as UTF-8 bytes. As hardening, since the words are ASCII, neither Unicode case mapping nor canonical equivalence is applied, so a lookalike such as the Kelvin sign or a Cyrillic `а` never matches. Wrong words (`fingerprint_mismatch`) leave the request pending, so a typo can be retyped. The third wrong attempt refuses the request for good (`fingerprint_attempts_exhausted`); its token was spent when it was received.

## Approval

The operator approves a pending request with the typed words and a grant: the token's own grant, or a narrowing of it. The authority checks, in order:

| Check | Reason |
|---|---|
| The request is held | `unknown_request` |
| It is pending, not approved, denied or refused | `request_not_pending` |
| The token's lifetime has not passed | `request_expired` |
| The typed text is the last two groups | `fingerprint_mismatch`, or `fingerprint_attempts_exhausted` on the third wrong attempt |
| The grant is the token's or narrows it | `widening_refused` |
| The chain given is whole: it starts at the first roster, which has no `previous_hash`, and each roster's `previous_hash` is the content hash of the one before. Each roster was accepted by a node as its predecessor's successor ([roster.md](roster.md#persistence-and-catch-up)), so its version rises along the chain and may skip versions, as a node's may | `chain_not_held` |
| The chain holds the roster the token was issued under, at its version and content hash, so it is that roster or a later one | `chain_not_held` |
| No roster of the chain gives the id to an identity or the [relay](roster.md#relay), so an id removed since is not used again, and a grant never ends refused as `invalid_relay` | `id_reused` |
| The [ceiling](#ceiling) allows the grant | `ceiling_exceeded` |
| The identity being replaced is still present, and the grant can hold that identity's relay marks as the head has them, by the rule [issue](#token) applies, since they may have changed after the token was issued | `stale_grant` |
| The next roster passes every check a node applies to it | the roster reasons of [signed-object.md](signed-object.md#rosters) |

A failure to sign or seal is `signing_failed` or `sealing_failed`, and a response larger than the [maximum](#response) is `response_too_large`. In each case nothing is approved, and the request stays pending.

**Narrowing.** The kind, id, owner, device class and superseded id are fixed. Labels and bindings may only be dropped; bindings are matched by role. A binding's expiry may be added or brought earlier. Each scope dimension of a binding may keep the token's list, keep a subset of its literal entries, or become restricted where the token's was unrestricted. Narrowing a pattern to a narrower pattern (from `github.com/*` to `github.com/acme/*`, say) is refused, since containment between patterns is not checked. `own` may be added, never removed, and `false` is never accepted. Caps may be lowered, and a dimension without a cap may gain one. The identity's expiry may be added or brought earlier. A vault-node grant may become an ordinary one, never the reverse.

### Ceiling

A request confirmed remotely, or with either half of either key held in software, is approved below a ceiling: nothing above the lowest ceremony level, and no vault role. The device's report can only lower what it gets. How its keys are held and how it was confirmed are the device's own word, which nothing proves: the ceiling protects against an honest device with a weak setup, and against a device that lies, the control is the operator's judgment at approval. Approval is refused (`ceiling_exceeded`) if any of these holds:

- the identity would be named in `vault_nodes`;
- it is a `console`;
- it is bound to a role holding a permission whose [floor](grants.md#catalog) needs a condition whatever the tier, or at the lowest ceremony level already: a touch on the device, the vault or the console, or a template. `schedule.tuning.write`, whose floor is a touch on the device, is one;
- a binding gives a permission whose floor is set by tier, such as `jobs.submit`, that is not held to the lowest level. Which permissions these are comes from their floors, not from the scope dimensions they allow. It is held there only when the binding has its own tier list, and that list is literal (no `*`) and names only tiers of the current roster whose ceremony is `auto`. The binding narrows every tier list of its role, so the role's own lists may use patterns or name other tiers. A binding pattern is refused even when it matches only such tiers today, since a later roster may add one it matches, and so is a binding without a tier list.

For a worker node, this changes nothing but the refusal of a vault role.

### The next roster

The authority writes the roster after the current head:

- the version is one more than the head's;
- `previous_hash` is the head's content hash;
- the epoch is unchanged;
- the identity is added, active, with the grant's fields and the claim's keys and protection;
- an identity being replaced is set `revoked` in the same version, and its id is never reused. Its relay mark, as the head has it, passes to the new identity and is cleared from the old one;
- a vault-node grant appends the id to `vault_nodes`.

It is signed as every roster is: by the development key alone, or by the vault node's identity key with the console's presence signature. In production that presence signature is the approval at the console. The library is given its signers and never drives that approval itself. The authority checks the roster as a node would before it signs anything else. It then signs a [checkpoint](roster.md#checkpoints) of it, with a lifetime of 300 seconds, and the response.

A **denial** marks the request denied. Nothing is sent: the device gives up when its token expires.

## Ledger

What the authority remembers between operations is its ledger: for each token, its id, hash, grant and expiry and whether it is spent; for each request received, its token id, its claim, how a replacement was shown, how many times wrong words were typed for it, and whether it is pending, approved, denied or refused; for each envelope refused when received, its SHA-256 and the last second it is kept; and for each prekey the authority published or restored, its id and expiry. The claim keeps the SHA-256 of its bytes, not the token. Nothing in the ledger is secret, and the authority's prekey private keys are not in it.

The ledger is stored after every operation that changes it, before the result is acted on, and the next authority starts from what was stored. A refusal can change it too: a request refused after it proved it holds the token spends the token, and wrong words count towards the third. So the ledger is stored after every request received and every approval, whether accepted or refused. Its stored form is a JSON object with `version` 2, `tokens`, `requests`, `refusals` and `published_prekeys`: each refusal an object with `envelope_hash` (the 32 bytes in base64) and `expires_at`, and each published prekey one with `id` and `expires_at`. A ledger of version 1, stored before refusals and published prekeys were kept, has neither: it is loaded as keeping none, and stored as version 2. A ledger of another version, or none, a version 1 ledger with either and a version 2 ledger lacking either are not loaded.

A refused request is never answered, so the coordinator offers it again until its slot closes, the same bytes each time. Every refusal about the request is kept in the ledger, by the SHA-256 of the envelope's exact bytes, whether or not it parses: every reason of [the authority's checks](#the-authoritys-checks) but three that come from the authority's own state. Those are `chain_not_held`, a chain that is not whole; `signer_not_authority`, which no authority the library creates meets; and `prekey_not_held` when the authority holds no prekey still open at all, or when the box names a prekey the authority published, that has not expired, and whose key it was not given. They say nothing about the request, so they are not kept: they are refused, and recorded, again at each run until the state is restored, and then the request is opened. While the authority holds a prekey, a box naming a prekey id it never published, or one past its expiry, is the request's refusal, `prekey_not_held` all the same, and is kept: anyone can write any prekey id into a box, before any key is used, and an expired prekey's key opens nothing again. Holding none, the authority opens no request at all, so not keeping such a refusal gives a sender nothing. The authority's owner stores the ledger that notes a prekey published before it writes the prekey where the next authority restores it from, so no prekey can be restored that the ledger never noted. An envelope the ledger keeps a refusal of is skipped, as a request it holds is, so each refused request is refused, and recorded, once; the device still needs a new token. Only those exact bytes are skipped, never a request id: another envelope under the same request id, such as junk sent first by someone who learned it, does not hide the device's own request. A refusal is kept until its token's expiry, when the coordinator's slot for it closes, and the clock tolerance after (120 s, [signed-object.md](signed-object.md#verification)), as the coordinator's clock may be that far behind; or for a token's lifetime from the refusal when the ledger holds no token the envelope names. The next sweep drops it, and the ledger stored after leaves it out. The ledger keeps at most a maximum of refusals, 1,024 unless the authority is given another from 16 to 16,384 (`invalid_maximum_refusals` otherwise). Past it, each new refusal drops the oldest kept, so a request whose refusal was dropped is refused, and recorded, again when offered again. The coordinator holds a request only under a slot the authority opened, one request a slot, so only more refused requests than the maximum within a token's lifetime, or a coordinator that sends what does not parse, reach it.

The prekeys' private keys are not in the ledger. The authority's owner keeps each one with the `enrollment-prekey` it published, in storage only the owner can read, and gives both to the next authority, which restores the prekey only if the object is its own `enrollment-prekey` for that key, passing every check a device applies and not expired (`invalid_prekey` reasons are the device's: the signed-object reason, `signers_not_authorized`, `invalid_console` or `invalid_public_key`). Without its prekeys, a new authority opens no request (`prekey_not_held`) and spends no token. It keeps no refusal for a prekey it published that has not expired, nor any while it holds no prekey, so a later authority given the prekeys opens the request. Copies of an authority share one ledger, and each operation on it runs whole, so a token is spent once however many requests arrive together. A stored ledger has one writer: two authorities that each load it could each spend a token.

A sweep removes every token whose lifetime has passed, with the requests received under it, every refusal past its last second, and every published prekey past its expiry, and drops every prekey held past its expiry. A request swept is then `unknown_request`, and a token swept is `no_open_token`.

## Response

An `enrollment-response` is a signed object ([signed-object.md](signed-object.md#enrollment-objects)):

| Field | Value |
|---|---|
| Signed by | The authority's identity key alone, under the signer reference of its `enrollment-prekey` |
| Audience | `enrollment` |
| Longest lifetime | 3600 s |
| Largest size | 4 MiB (4 194 304 bytes) |
| Body | Strict I-JSON: `request_id`, the request answered; `request_hash`, base64 SHA-256 of its claim; `sealed`, a base64 box. Both are canonical base64 ([signed-object.md](signed-object.md#conventions)) |

The box has one recipient: the id the device asked for, with the request id as the prekey id and the reply key as the prekey. It is bound to the purpose `enrollment-response` and to the response object's fleet, signer and unique id. AES-GCM does not commit to its key, so each enrollment box has exactly one recipient, and a box with more is refused when opened. The box holds strict I-JSON, its bytes in canonical base64 ([signed-object.md](signed-object.md#conventions)):

```json
{"trust": {"mode": "production",
           "genesis_anchor": {"vault_node": "<id>", "vault_node_key": "<base64>",
                              "console": "<id>", "console_presence_key": "<base64>"}},
 "id": "<the identity's id>",
 "roster": "<base64 roster object: the roster that adds the identity>",
 "checkpoint": "<base64 roster-checkpoint object naming that roster>"}
```

Under the development key, `trust` is `{"mode": "development", "development_key": "<base64>"}`. These are the members of the [fleet trust file](roster.md#the-fleet-trust-file), without the fleet id, which the signed header carries. The checkpoint is the one the authority signs with the roster at approval.

The response carries one roster, whatever the fleet's history: the device catches up the rest itself, through the coordinator, before it adopts anything ([Adoption](#adoption)). A roster is at most 1 MiB, and the response carries it base64-encoded twice, once in the box and once for the box, so a response is under 2 MiB. The authority sends none larger than 4 MiB (4 194 304 bytes), and the device reads none larger; approval checks the response's size (`response_too_large`).

## Adoption

The device adopts a response in two parts. First it opens the response, with the checks below in order. Any failure leaves nothing written, and is an `enrollment_response_refused`, except `engine_too_old` (below).

| Check | Reason |
|---|---|
| It is at most 4 MiB | `response_too_large` |
| The object parses | the signed-object reason |
| Its header signer is the authority of the checked `enrollment-prekey`, with no presence signer | `response_signer_mismatch` |
| Every signed-object check except replay, under the key the bundle pinned. A signature that does not verify is `response_signer_mismatch` | the signed-object reason |
| The body is strict I-JSON of this shape | the body reasons of [roster.md](roster.md) |
| It names this request's id and the hash of the claim sent | `request_mismatch` |
| The box parses and has exactly one recipient | `invalid_sealed_payload` |
| The box opens with the reply key, as the id asked for, under the response's binding | the opening reasons of [sealed-box.md](sealed-box.md#opening) |
| The plaintext is strict I-JSON of this shape, and `roster` is a roster object | `invalid_response` |
| It assigns the id asked for | `id_mismatch` |
| The trust fits the authority: development trust whose key is the authority's own, from the development key; production trust with a genesis anchor and nothing else, from a vault node | `trust_mismatch` |
| The roster's `minimum_engine_version`, read by itself as a node reads it ([roster.md](roster.md#roster-document)), is a version, and this engine's meets it. The response's signature vouches for the roster, so it is read before the rest of the roster, which a newer engine may write in ways this one cannot decode | `invalid_engine_version`, then `engine_too_old` |
| The rest of the roster decodes | `invalid_response` |
| `checkpoint` is a `roster-checkpoint` whose header signer is the authority, with no presence signer, naming `roster` by its content hash, version and epoch | `checkpoint_mismatch` |

Then it catches up. The approval published the roster to the coordinator before the response, so the device, now listed under its new keys, asks for the chain with [signed directory requests](job-queue.md#the-directory): the first signed under roster version 0, each next one under the newest version it received, until it holds the version the checkpoint names. A request refused after its signature verified carries the rosters too, as for any new identity. The device keeps what it receives in memory only and then checks, in order:

| Check | Reason |
|---|---|
| Every roster from version 1 verifies in turn from the response's trust, as a node verifies its chain, up to the version the checkpoint names; rosters after it are left to the node's own catch-up | the roster reasons of [signed-object.md](signed-object.md#rosters) |
| The chain holds that version with the checkpoint's content hash: it does not stop before it, skip it, or hold another roster at it | `chain_mismatch` |
| In production, that roster names the authority in `vault_nodes`, active, with the key the bundle pinned | `authority_not_vault_node` |
| It lists the device, active, under exactly its kind, identity key, presence key (or none) and each half's protection | `device_not_listed` |
| In production, the roster that first lists the device carries the presence signature of the console the device's words showed, holding that key in the roster before it (or in the genesis anchor) | `console_mismatch` |
| The checkpoint verifies against that roster as a node verifies a stored checkpoint: signed by one of its vault nodes (or the development key), without the freshness checks, since the response's own lifetime bounds the answer | the checkpoint reasons of [roster.md](roster.md#checkpoints) |

While it catches up, the device reads each roster, unverified, only for its version and epoch, to choose what to ask for next. From a roster whose minimum it refuses it reads them without decoding the rest, so that the roster is kept, and the first check above reports it after its signatures, rather than dropped.

A roster refused as `engine_too_old`, the response's or one of the chain, means the device's engine is behind the fleet's, not that the answer is wrong: the enrollment ends as for any refusal, logging both versions in `detail`, but raises no `enrollment_response_refused`. The operator upgrades the engine and issues a new bundle.

Only then does the device write its trust file, pin its id and store the chain. The trust it adopts was vouched for twice: by the key the bundle pinned, which signed the response and the checkpoint, and by the chain, which verifies from it to a roster naming that key. The coordinator only relays: a coordinator that withholds rosters stops the enrollment, and one that serves other rosters is refused.

## Replacement

A key is never replaced in place, and an id is never reused. When a device's hardware is replaced, its state directory is lost, or a software key moves to hardware, it enrolls again under a **new id**. The token names the old id it supersedes. If the device still holds the old key, it adds a proof by that key (role 3). The approval sets the old identity `revoked` in the same roster version that adds the new one.

The new identity takes over the old one's [relay mark](roster.md#relay), read from the head roster when the request is approved, and the old identity's mark is cleared in the same roster. A revoked identity's mark still counts toward the 256 marked identities, so clearing it keeps the count where it was and leaves no mark on an identity no one uses. Neither the grant nor the token carries a mark: the marks come only from the roster. A grant that could not hold the old identity's marks is refused when the token is issued (`invalid_grant`), and again at approval if the marks changed since (`stale_grant`); the roster's own check (`invalid_relay_use`) stays behind both. To replace a marked identity with one that cannot hold its marks, clear or change them in a roster change first, so that dropping them is deliberate. The authority's approval screen shows the marks the new identity will carry, or `none`.

The device learns its marks only from the roster it adopts: the bundle does not carry them, and the device holds no roster before the response, so its words screen cannot show them. Once enrolled, `cerebryte enroll` says them on its last line, and a worker logs them with `enrollment_completed` ([worker.md](worker.md#enrollment)).

A worker never adds that proof: it enrolls into a new state directory, so its request shows as `old_key_unavailable`. Revoking or suspending an identity without replacing it is a roster change by the authority; in a development fleet, `cerebryte-dev fleet set-status` makes it.

## Routing

The coordinator stores and forwards the enrollment messages, and decides nothing: it opens none of them, the device checks everything it is served against its bundle and reply key, and the authority checks every request against its own ledger. Its operations ([`openapi.yaml`](../../Sources/CerebryteAPI/openapi.yaml)) are all `direct`: answered on a direct connection to the coordinator, never through a relay.

| Operation | Caller | What it does |
|---|---|---|
| `PUT /enrollment/authority` | the authority | Holds its signed `enrollment-prekey`, the newest by the order submitters apply to node prekeys, once it passes every check a device makes under the authority's key |
| `GET /enrollment/authority` | anyone | The authority's identity key, from the roster for a vault node or from `fleet-trust.json` for the development key, and the newest `enrollment-prekey` held whose signer is still an authority; `not_found` otherwise |
| `PUT /enrollment/tokens/{tokenId}` | the authority | A signed `enrollment-token` naming the path's token id (`path_body_mismatch`) opens one request slot until the object expires. The token never reaches the coordinator |
| `POST /enrollment/requests` | a device | The envelope, at most 64 KiB, media type `application/vnd.cerebryte.enrollment-request`: the one state-changing request that is not a signed object. Taken under an open slot of its token id, once |
| `POST /enrollment/requests/pending` | the authority | A signed `enrollment-pending`, recorded against replay, answered with every request held that has no response and whose slot has not expired, oldest first |
| `PUT /enrollment/requests/{requestId}/response` | the authority | Holds its signed `enrollment-response` for a request held, the one its body and the path name (`path_body_mismatch`, `not_found`) |
| `GET /enrollment/requests/{requestId}/response` | the device | The response, exact bytes; 204 while there is none; `not_found` for a request not held |

The authority's objects are signed as a checkpoint is: one identity signature by a vault node of the coordinator's current roster, or the development key under development trust (`signers_not_authorized`); they are in [signed-object.md](signed-object.md#enrollment-objects). Because the response names a roster after the coordinator's, the authority publishes the roster and its checkpoint before the response.

A request under a token id with no open slot, never announced or expired, is `token_not_open`: someone holds an unannounced or expired bundle, or is guessing token ids. The coordinator counts every attempt, and raises `enrollment_without_token` at most once per window (900 s by default, set with `serve --enrollment-alert-window-seconds`), whatever token id each names, with the count not raised since. A slot takes one request: another under it is `token_used`. The same envelope again is answered as before while the request is held, even after its slot has closed, and another envelope under the same request id is `conflicting_resubmission`; so is another response for a request that holds one. The held request is looked for first, then the slot, and both with a read: only a request to be held takes a write. A request id the coordinator still stores but no longer holds, before the sweep drops it, is still taken, so another envelope under it is `conflicting_resubmission` under a slot still open and not yet used; under a used slot it is `token_used`, since the slot is checked first.

Anyone who learns a token id before its device sends, from the announcement on its way to the coordinator or by reading the coordinator's store, can send a request of their own under it first and use up the slot. That request can never be approved, since it cannot carry the token, which travels only in the bundle, so this denies the enrollment and nothing more: the device's own request is `token_used`, the authority refuses the other one when it takes it in, and the operator issues a new token.

What the coordinator keeps, and for how long:

| Held | Until |
|---|---|
| The authority's newest `enrollment-prekey` | its expiry and the clock tolerance |
| A slot | its `enrollment-token`'s expiry |
| A request with no response | its slot's expiry and the clock tolerance, so a response signed at the slot's last second still arrives. A denied request is never answered, and this is how it ends |
| A request with its response | the response's expiry and the clock tolerance, at most an hour |

The sweep deletes each once its time has passed.

### What a caller with no key costs

Three operations take no signature: reading the authority, sending a request and reading a response. Anyone who reaches the listener may call them, as often as they like, so each has a bound, and none lets such a caller change what the coordinator holds for another device. The coordinator opens nothing it is sent: an envelope is parsed, never unsealed, so no request costs it a signature check or a decryption. The four operations that take the authority's signature are open to the same caller, and cost it what [The signed operations](#the-signed-operations) says.

| Operation | What one call costs | Bound |
|---|---|---|
| `GET /enrollment/authority` | One read of the prekey held and the current roster | Logs nothing and writes nothing |
| `POST /enrollment/requests` | The body, refused as `body_too_large` once it passes 64 KiB; a parse; up to three reads: the request stored under its request id, its token id's slot, and whether a request already holds that slot. A request a slot takes makes the same reads again inside its write | A write only for the one request a slot takes, so the coordinator holds at most one request for each slot the authority opened. Each refusal reason is logged once per window, `enrollment_without_token` is raised once per window, and every attempt is counted |
| `GET /enrollment/requests/{requestId}/response` | One read; the response, exact bytes | At most the response the authority stored, which is at most 4 MiB: the coordinator refuses a larger one as it reads the body, before any check. Logs nothing and writes nothing |

Nothing a caller with no key sends takes, replaces or answers another device's request. Another envelope under the device's token id is `token_used`. Another under its request id is `conflicting_resubmission`, whichever slot it names, since the held request is looked for first. A request id no longer held, but not yet swept, is still taken: another envelope under it, naming a slot still open and not yet used, is `conflicting_resubmission` too. Only the authority's signed response answers it. Reading the response, as anyone holding the request id may, leaves it held for the device: it is sealed to the device's reply key, so the reader learns its size and when it was stored, and nothing in it.

The listener answers only over TCP, on the connection that asked, and answers no datagram. A caller cannot have a response sent to an address it names: what it draws, it receives itself. Each read holds the response in memory until it has been sent, so these reads hold at most the listener's connection limit, plus 3 for a burst of accepts, times twice the response's size. The listener's request read deadline and idle timeout bound how long a caller can hold a connection while it sends, or between requests, as for every operation, but not while an answer waits to be sent: its bounds on delivering answers do. A caller that asks for the response twice on one connection, without waiting, and reads nothing has the second request in flight while the first answer waits, and the connection holds up to about 2 × 4 MiB with a stored response of the largest size, until the bytes its client acknowledged fall short of `write_min_bytes_per_second` past `write_stall_seconds`: at the defaults, about 55 to 105 s for a caller that reads nothing with the receive buffers measured on macOS loopback, longer for one whose receive buffer takes more, and at most `write_wait_max_seconds`. On every connection the listener can hold, with the caller connecting and asking again as each is closed, that is about 1 GiB at the default `connections_max` of 128, and about 32 GiB at its maximum of 4 096. A caller that keeps the answers waiting by reading at the rate holds the same, paying the rate on every connection, and is closed at `write_wait_max_seconds`, 300 s by default. One that asks for one response at a time and reads each at the rate holds one, up to 4 MiB, on each connection for as long as it reads, closed by neither bound. This is an accepted risk. The caller cannot choose the size: it gets only what the authority stored, and a real response is far smaller than the limit. It must hold a request id, which it reads only on the path between a device and the coordinator. And the memory is bounded by settings the operator chooses ([operations.md](../operations.md#connection-limits)).

On a listener beyond loopback, a party on the local network reads the ids in the clear: the token id in the announcement's path and in every envelope, and the request id in the receipt and in each response read. With the token id it can use up a slot before the device sends, as [Routing](#routing) says. With the request id it can read the sealed response. Neither lets it enroll, read a request, or forge or replace an answer. The authority read's clock times are not signed, which [time.md](time.md#enrollment) covers.

#### The signed operations

The four operations that take the authority's signature can be called by anyone too: `PUT /enrollment/authority`, `PUT /enrollment/tokens/{tokenId}`, `POST /enrollment/requests/pending` and `PUT /enrollment/requests/{requestId}/response`. A caller with no key gets nothing from them but a refusal, and each call costs:

- the body, read before any check and refused as `body_too_large` once it passes 64 KiB, or 4 MiB for a response;
- a parse;
- at most one signature check, against the key the object names: one the current roster lists, or the development key on a development fleet. Only a vault node's key, or the development key, is then authorized. A copy of the authority's own prekey, which anyone can read from `GET /enrollment/authority`, passes that check and is checked once more, as a device checks it, before it is answered with the prekey held.

Each call's checks run in one of the coordinator's verifications, the slots it shares with hellos and with the signed operations answered outside a session ([operations.md](../operations.md#the-cap-on-verifications)), so a flood of these takes no more cores than `verifications_max`. While none is free, the call is refused at once with 503 `verification_busy` and `Retry-After: 1`, before any check: nothing of it is recorded, so the same bytes may be sent again once the wait is over, as the development tool's `--send` does, up to three times. Each such refusal is counted in `verification_busy_total`, and logged at most once a minute per operation.

A refusal logs nothing else: the coordinator logs only a roster change from these operations, and the failed check raises no alert and records nothing against replay. Each refusal is counted in `queue_rejections_total`.

## The coordinator

The coordinator enrolls as a node, through the same ceremony as a worker, under an id of its own: never a worker's, even on the same Mac. Its token binds the built-in `coordinator` role, which holds `node.route` and `roster.read` ([permissions.md](../permissions.md#roles)). `node.route` carries ciphertext and authorizes nothing: no operation is allowed because of it, and it satisfies no other permission. Sessions check for it by name, so that only an identity holding it can answer as the coordinator: a client sends a hello only to a responder its own roster lists, active, holding it ([session.md](session.md#the-client)). Once its identity is pinned, the coordinator answers sessions as it, with the key it pinned, while its current roster lists it as current ([session.md](session.md#over-the-api)). The roster requires capacity caps on every node, so the coordinator's identity has them too, and they mean nothing: without `node.jobs.run` it never claims work, is never a job's recipient and is never raised as `node_without_prekey` ([job-queue.md](job-queue.md#prekeys)).

It enrolls while it serves. `cerebryte-coordinator serve` on a state directory whose queue has pinned no identity logs `awaiting_enrollment` once and serves everything else as before. `cerebryte-coordinator enroll --state-dir <dir> --bundle - --node-id <id>` hands the bundle to it, beside its `fleet-trust.json`, and prints the 12 words once the request is held, with the options and output of `cerebryte-worker enroll` ([worker.md](worker.md#enrollment)). The service makes the node key, never `enroll`, since a Secure Enclave key works only for the kind of process that made it ([worker.md](worker.md#hardware-keys)).

It takes the worker's steps, keeps the same files and ends for the same reasons, with these differences:

- Every call is answered by its own handlers in process: the request goes into its own queue and the authority's response comes out of it, checked as any device checks them.
- It holds the fleet's trust before it enrolls, since every roster it routes verifies from it, and enrolls only into the trust its queue loaded from `fleet-trust.json` at start: a response whose trust is any other, or an adoption kept under another, is refused as `fleet_trust_mismatch`, which raises `enrollment_response_refused`. Its enrollment neither reads the file again nor writes it.
- To finish, it verifies the adopted chain again from that trust and checks that the newest roster lists its id with the key it made, in roles that hold `node.route` and not `node.jobs.run`. A token for any other role ends the enrollment, as `node_route_not_held` or `node_jobs_run_held`, so a coordinator enrolled by mistake as a worker is never pinned. It then pins the id, its public key and the request id in the queue database (queue migration 6), only while the queue's current roster lists the id, active and unexpired, under that key: an identity suspended, revoked or expired since the adoption ends the enrollment as `identity_not_active`, and one the roster lists under another key, or not at all, as `identity_key_mismatch` or `identity_not_listed`. A queue that holds no roster at all ends it as `roster_unavailable`. The check and the pin are one turn of the queue, so no roster adopted can come between them. It then logs `enrollment_completed` (`node_id`, `request_id`, `roster_version`) and removes the enrollment files, keeping the node key. It stores none of the adopted rosters: the authority published them to it before the response.

A restart at any step resumes the enrollment, as for a worker. A file it cannot read or write, or a queue it cannot reach, never stops it serving: it logs `enrollment_paused` with the error and takes the step again 30 s later.

The pin is made once. The database refuses any change to it, a second row or a replace included, the same identity pinned again is answered as before, and another is refused (`conflicting_resubmission`). A bundle handed to a coordinator that is enrolled is refused as `already_enrolled`, and its key and id stay as they are. One handed to a coordinator that holds a node key with no id pinned, as after restoring a snapshot from before its pin, is refused as `node_key_not_pinned`: the key is neither used nor removed. How to give a coordinator a new key, or enroll one again in that state, is not yet specified.

At every start, once enrolled, the coordinator logs `coordinator_identity` (`node_id`, `key_storage`) when its state directory holds the key it pinned and its current roster lists it as current; `coordinator_key_unusable` (`node_id`, `reason`) when the key is not the one pinned; and `coordinator_identity_not_current` (`node_id`, `reason`), a warning, when the roster no longer lists the id, active, under that key. It serves either way: its key will carry sessions, and no signed work depends on it.

## Operator devices

An operator device, such as an operator's laptop, enrolls as a client through the same ceremony as a node, from a token issued for an `operator-device` (`cerebryte-dev enrollment token --kind operator-device` in a development fleet, bound to the built-in `operator-submit` role unless told otherwise, with no capacity caps; `--tier` holds every binding to the tiers named). It takes a worker's steps and keeps the same files in its state directory ([worker.md](worker.md#enrollment)), with these differences:

- Its request claims an `operator-device`, whatever the token: the authority refuses it under a node's token (`grant_mismatch`), as any claim whose kind is not the token's.
- Its identity key is made in the Secure Enclave by default, with no access condition, in the node key files a node uses (`node-hardware-key`, or `node-key` when told to hold it in software). A software key is recorded as such in the request, so the [ceiling](#ceiling) applies: an `operator-submit` binding is then approved only when it is held to tiers whose ceremony is `auto`, such as a development fleet's `routine` (`--tier routine`), and refused as `ceiling_exceeded` otherwise, even when the words are compared at the device's own console. It has no presence key.
- Just before it keeps the request, it keeps the coordinator address it reached, with the request's id, in `enrollment-coordinator.json`, mode 0600, so `cerebryte enroll` resumed sends there again; a resume sent to a coordinator given with `--coordinator` that holds the request or answers it replaces the address, in one rename ([cli.md](../cli.md#enrollment)). A worker keeps none: its service is given its coordinator each time it starts.
- To finish, it verifies the adopted chain again from the response's trust, checks that the newest roster lists its id with the key it made, then stores the chain and pins the id with its public key in `client.sqlite`, in one transaction. It logs `roster_adopted` (`source` `enrollment`) for each roster and `enrollment_completed` (`identity_id`, `request_id`, `roster_version`), writes `fleet-trust.json` and removes the enrollment files. `cerebryte enroll` then prints the id, the roster version and the [relay marks](#replacement) that roster gives the id, or `none`. An answer that fails its checks is logged as `enrollment_response_refused`, a warning.

The pin is made once: the database refuses any change to it. Once its trust file is written, the client refuses another bundle, as a worker does. From then on it keeps its roster current and opens its sessions as [session.md](session.md#the-client) describes.

## Test vectors

The three files share the shape of the other vector files ([signed-object.md](signed-object.md#test-vectors)): a description, fixed inputs, base64 objects, and cases that each expect `accepted` or a reason from the tables above. Keys are throwaway, and the X-Wing seeds included let the boxes be opened.

[`spec/vectors/enrollment-request.json`](../../spec/vectors/enrollment-request.json) holds:

- the authority (fleet id, `now`, roster id, identity key, the `enrollment-prekey`'s id and X-Wing seed, minimum suite);
- the bundle every case uses;
- the token, its hash and its id;
- the grant that the request cases are checked against, and the replaced identity's key.

Its cases cover:

- bundles: valid; an address hint with colons; an uppercase fleet id; padding; unused bits set; a short token; a trailing newline; leading zeros; missing and empty fields; newer and other versions;
- `enrollment-prekey` objects with a served key: valid from a vault node and from the development key; another key served or signing; another fleet or audience; a node's `prekey` type; expired; too long; a presence signature; each console rule; a key that is not X-Wing or that HPKE refuses; an unknown member;
- envelopes: accepted with and without the old key's proof, with the claim hash; each reason of the checks after the box opens; and two opening reasons, a second recipient (`invalid_sealed_payload`) and a box sealed as another identity's request (`payload_unseal_failed`). Each refusal says whether it spends the token. The other opening reasons are covered by [`spec/vectors/sealed-box.json`](../../spec/vectors/sealed-box.json).

[`spec/vectors/enrollment-fingerprint.json`](../../spec/vectors/enrollment-fingerprint.json) holds fingerprint inputs field by field, with the input bytes in hex, the 12 words, the six the authority shows (`shown_words`) and the six the operator types (`typed_words`). The cases are a vault node with its console, the development key, a presence key, another kind, and a 255-byte id. It also holds typed words that match the last two groups or do not: case, whitespace, order, one group only, too few or too many words, joins and punctuation, lookalike and fullwidth letters, and a combining accent. Fingerprints are deterministic, so compare them byte for byte.

[`spec/vectors/enrollment-response.json`](../../spec/vectors/enrollment-response.json) holds:

- the device's state: `now`, the bundle, the served key and `enrollment-prekey`, the claim it sent, and its reply key's seed, named by the request id;
- `rosters`, every roster a case's chain names, by name;
- responses, each with the chain the device caught up, by roster names: one accepted, with the id and each roster's content hash; and each adoption reason of the tables above except `response_too_large`. Of the signed-object, body, opening, roster and checkpoint reasons it passes on, each kind has at least one case. A roster needing engine 999.0.0 (`engine_too_old`) and one whose minimum is `v1.0` (`invalid_engine_version`) each have a member this engine does not know, so they pin that the minimum is read before the rest of the roster. The cases assume an engine at 0.1.1 or later, below 999.0.0.

Its rosters list only the authority, its console and the device, to keep the file small. Responses refused before the box is opened hold an empty object in their box. The size bound has no vector, since one would be over 4 MiB.

The Swift tests regenerate these files with new throwaway keys, as described in [signed-object.md](signed-object.md#test-vectors). A file is left untouched while its cases are unchanged and still pass.
