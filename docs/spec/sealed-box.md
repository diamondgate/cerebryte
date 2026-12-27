# Sealed boxes and prekeys

Status: implemented in `CerebryteProtocol` (`SealedBox`, `PrekeyVerifier`) and `CerebryteJobs` (`RecipientSelection`, `DirectoryPrekeys`, the payload's opening), with test vectors in [`spec/vectors/sealed-box.json`](../../spec/vectors/sealed-box.json) and [`spec/vectors/prekey.json`](../../spec/vectors/prekey.json), and for the X-Wing KEM itself in [`spec/vectors/xwing.json`](../../spec/vectors/xwing.json). Every job payload is sealed ([job-spec.md](job-spec.md#payload)). Workers make, publish and delete prekeys and open boxes ([worker.md](worker.md#prekeys)); the coordinator holds and serves prekeys, keeps each job's recipients and offers a job only to them ([job-queue.md](job-queue.md#prekeys)); `cerebryte-dev` seals the jobs it signs ([Getting started](../getting-started.md#run-a-worker)).

A sealed box carries a payload that only its recipients can read: a job's payload, sealed by its submitter to the nodes that may run it. The payload is encrypted once, and its key is wrapped for each recipient with HPKE ([RFC 9180](https://www.rfc-editor.org/rfc/rfc9180)) and the X-Wing hybrid KEM (ML-KEM-768 with X25519) to that node's current prekey. A prekey is a short-lived X-Wing public key, published by the node in a signed object.

The coordinator routes boxes and reads only their recipient list, never a key. Each recipient opens the box itself, after it has verified the signed object that carries it.

```mermaid
flowchart TD
  N["Node makes a prekey<br/>and signs it"] --> C["Coordinator keeps<br/>each node's newest prekey"]
  C --> S["Submitter reads the prekeys<br/>and checks each one<br/>against its own roster"]
  S --> R["Submitter chooses the<br/>recipients and seals<br/>the payload to them"]
  R --> J["Submitter signs the job spec<br/>that carries the box"]
  J --> P["Coordinator offers the job<br/>only to a recipient"]
  P --> O["Worker verifies the job spec,<br/>then opens the box<br/>with its private prekey"]
```

Conventions (integers, `short`, `long`, tokens, `||`) are those of [signed-object.md](signed-object.md#conventions). No cryptography is first-party: HPKE, X-Wing, AES-GCM and SHA-256 come from CryptoKit on Apple platforms and swift-crypto (BoringSSL) elsewhere. First-party code frames bytes, pads and binds.

## Layout

```
SealedBox =
  u16 Version                 1
  u16 Suite                   1
  u8  RecipientCount          1 to 16
  Recipient[RecipientCount]   in ascending byte order of node id, each id once
  long(Content)               12-byte nonce || ciphertext || 16-byte tag

Recipient =
  short(NodeID)               the recipient's roster id, a token
  PrekeyID                    16 bytes: the unique id of the prekey object sealed to
  long(Encapsulation)         1120 bytes
  long(WrappedKey)            48 bytes: the 32-byte content key and a 16-byte tag
```

Suite 1 is the fleet's suite 1 ([protocol.md](../protocol.md#suite)): for boxes, HPKE base mode with the X-Wing KEM (KEM id `0x647a`), HKDF-SHA256 and AES-256-GCM. The box's suite is checked against the roster's `minimum_suite`, as a signed object's is. Nothing is negotiated. A change to the X-Wing or HPKE documents becomes a new suite.

The **header** is the bytes from `Version` through the last recipient. Ids are compared as bytes, never as text.

A box parses only when all of these hold; otherwise it is `invalid_sealed_payload`:

- `Version` is 1;
- `RecipientCount` is 1 to 16, and that many recipients follow;
- each `NodeID` is a token;
- the ids are in strictly ascending byte order, so each appears once;
- every length field fits in the bytes that remain;
- nothing follows `Content`.

Only then is the suite judged. A suite this engine does not implement is `unknown_suite`. For suite 1, an encapsulation that is not 1120 bytes, a wrapped key that is not 48, or content that is not a nonce, a whole number of 1024-byte buckets (at least one) and a tag is `invalid_sealed_payload`.

A router can parse the header and learn whom a box is for. The recipient list tells it nothing its roster does not already say.

Size: each recipient takes 1193 bytes plus its id. The content is 32 bytes plus the padded plaintext. A 1 KiB payload sealed to 16 nodes is about 21 KB, well inside the job spec's 1 MiB limit ([job-spec.md](job-spec.md#object-types)).

## Binding

A box is bound to the signed object that carries it, so a box copied into another object does not open. It cannot be moved to another fleet, purpose or recipient list either.

```
Binding =
  short("cerebryte/v1/seal/" || Purpose)
  FleetID                     16 bytes: the carrying object's fleet id
  SignerReference             the carrying object's header signer
  UniqueID                    16 bytes: the carrying object's unique id
```

`SignerReference` is encoded as in [signed-object.md](signed-object.md#signer-reference). Purposes are `job-payload`, `enrollment-request` and `enrollment-response`.

For each recipient, the content key is sealed with HPKE's single-shot seal to the recipient's prekey. `WrapContext = Binding || short(NodeID) || PrekeyID` serves as both HPKE's `info` and the associated data.

The padded plaintext is encrypted once with AES-256-GCM. It uses a fresh random 32-byte content key and a random 12-byte nonce. The associated data is `Binding || SHA-256(header)`. A box with a recipient added, removed, reordered or swapped therefore does not open for anyone.

The carrying object's signature already covers the box. The binding stops a submitter lifting someone else's ciphertext into its own object.

## Padding

The plaintext is `u32 length || payload || zero bytes`. The zeros run up to the next multiple of 1024 bytes, and an empty payload still takes one bucket. The carrying object therefore shows a size bucket, not the payload's exact length.

When a box is opened, all of these must hold; otherwise the result is `invalid_payload`:

- the length fits the plaintext;
- the padding is the shortest that reaches a multiple of 1024;
- every padding byte is zero.

## Opening

A recipient opens a box after it has verified the carrying object. It checks in this order and stops at the first failure. The first check is the job payload's, made where a job spec's `payload` is read ([job-spec.md](job-spec.md#payload)); every other is the box's own, whatever carries it. So a box that does not begin with version 1 is `payload_not_sealed` as a job payload, and `invalid_sealed_payload` given to the box's parser, as the [test vectors](#test-vectors) give boxes.

| Layer | Check | Reason |
|---|---|---|
| Job payload | The bytes of the job spec's `payload` are a box: they begin with `Version` 1. A job payload that does not is cleartext, which no worker or coordinator accepts | `payload_not_sealed` |
| Box | The box parses ([Layout](#layout)), its `Version` 1 included | `invalid_sealed_payload` |
| Box | Its suite is one this engine implements | `unknown_suite` |
| Box | Its suite is at least the roster's `minimum_suite` | `suite_below_floor` |
| Box | The opener's roster id is one of the recipients | `payload_not_for_this_node` |
| Box | The opener still holds the private prekey named for it | `prekey_not_held` |
| Box | The wrapped key and then the content open under the binding of the object that carries the box | `payload_unseal_failed` |
| Box | The length and padding are right ([Padding](#padding)) | `invalid_payload` |

Sealing refuses:

| Case | Reason |
|---|---|
| No recipients; with none left, nothing is sent, and a payload is never sent in cleartext instead | `no_recipients` |
| More than 16 recipients | `too_many_recipients` |
| Two prekeys of one node | `duplicate_recipient` |
| A payload too large for the box's `u32` content length | `payload_too_large` |
| A binding whose signer cannot be encoded | `invalid_binding` |
| A recipient id that is not a token, or a failure inside the cryptographic library | `sealing_failed` |

A job payload can be sealed only to a prekey that passed the checks below, so a submitter never seals to a key no roster node signed. Enrollment boxes are sealed to keys the enrollment checks vouch for instead, with the same key checks ([enrollment.md](enrollment.md#request)). All reasons are stable strings, used as metric labels.

## Prekeys

A prekey is a signed object of type `prekey` ([signed-object.md](signed-object.md)).

| Field | Value |
|---|---|
| Signed by | A `node` identity, with its identity key alone |
| Audience | `fleet` |
| Longest lifetime | 172 800 s |
| Body | Strict I-JSON `{"public_key": "<base64>"}`: a 1216-byte X-Wing public key, in canonical base64 ([signed-object.md](signed-object.md#conventions)) |
| Body limit | 64 KiB, as sent to the coordinator |
| Prekey id | The object's unique id |

A node makes a new prekey:

- at start, when it holds none that is still valid;
- every 24 hours;
- as soon as it adopts a roster that raises the epoch;
- when the coordinator holds a prekey of the node that the node does not hold.

It publishes the current one to the coordinator, which serves the newest valid prekey of every node to submitters ([job-queue.md](job-queue.md#the-directory)). It keeps each private prekey for as long as a job spec sealed to it can live: more than 86 640 s past the prekey's expiry, and longer while an attempt sealed to it has not ended ([worker.md](worker.md#prekeys)).

The 48-hour lifetime lets a node miss one rotation and still be sealed to. A prekey is a software key, because secure hardware holds no X25519 key. Its private half never leaves the node. The node stores it as its 64-byte integrity-checked representation: the 32-byte seed, then the SHA3-256 of the public key. A damaged file is therefore refused rather than read as another key. Elsewhere, such as in the test vectors, X-Wing private keys are given as their 32-byte seed. They are never derived with HPKE's DeriveKeyPair.

A submitter checks each prekey it reads against its own roster before sealing to it. It runs every check of [signed-object.md](signed-object.md#verification) except replay: a prekey is read many times, so reading one again is not a replay, and nothing is recorded. The checks use the roster's fleet id and minimum suite, the highest epoch the submitter has seen, and the clock tolerance. Then:

| Check | Reason |
|---|---|
| Every signed-object check except replay, in that order | the signed-object reason; a development-key signature is `development_signer_not_accepted` |
| One identity signature, by an active `node` identity of the roster, and no presence signature | `signers_not_authorized` |
| The body is strict I-JSON with exactly the member `public_key` | the body reasons of [roster.md](roster.md) (`malformed_body`, `duplicate_member_name`, `unknown_field` and the rest) |
| `public_key` is an X-Wing public key of 1216 bytes that re-encodes to the same bytes, and HPKE will encapsulate to it: its ML-KEM part passes the encapsulation key check of FIPS 203, which a parser need not apply | `invalid_public_key` |

A prekey accepted under a development roster is marked as accepted under the development key, as every signed object is.

The prekeys come from the coordinator, which adds no authority, so a submitter bounds what it reads before it checks any signature:

| Bound | Reason |
|---|---|
| Each prekey is at most 64 KiB | `prekey_too_large` |
| A copy of a prekey already read, by content hash or by unique id, is dropped | none: it is skipped |
| At most two prekeys per node are checked; each costs a signature check and a trial encapsulation | `too_many_prekeys` |

A prekey refused for any reason is left out, and the submitter's tool reports it with its reason.

## Recipients

A submitter chooses the recipients from its own verified roster. Placement offers a job by the same rules ([worker.md](worker.md#verifying-a-job-spec), check 4). A node is a recipient when, at the time of sealing:

- it is an active `node` identity that has not expired;
- its `node.jobs.run` grant covers the job's class and at least one of the node's roster labels;
- every label the job asks for is one of the node's roster labels;
- its `capacity_caps` in the roster can hold the job's resources, by the rule [placement](job-queue.md#placement) applies: memory, GPUs and macOS VM slots, each within its cap. A dimension with no cap holds anything a node can report. CPU is not placed on yet;
- it has a valid prekey: one checked against that same roster and inside its validity, widened by the 120-second tolerance. When a node has several, the one issued last is used; ties go to the later expiry, then the greater prekey id, then the greater signed bytes, so the order prekeys arrive in never matters.

A node whose grant and labels cover the job but which is left out anyway is reported by the submitter's tool, with a reason:

| Reason | Why |
|---|---|
| `caps_too_small` | Its roster caps can never hold the job's resources, so placement would never offer it the job. This reason applies whether or not the node has a prekey. |
| `no_valid_prekey` | It has no valid prekey. |

With no recipient left, the submitter refuses to sign (`no_recipients`). With more than 16, sealing is refused (`too_many_recipients`).

A node that is offline when its prekey expires is left out of new jobs until it returns and publishes a new one. A job sealed while it was away can never run on it. That is the cost of sealing before placement.

## Test vectors

[`spec/vectors/sealed-box.json`](../../spec/vectors/sealed-box.json) holds:

- an `opener` block: the minimum suite, the default binding, that binding's encoding in hex, and 18 nodes' prekeys, each with its id and 32-byte X-Wing seed;
- an `objects` map of base64 boxes;
- the cases.

Each case's `opening` names the recipient that opens its boxes. Where it differs from the opener block, it also gives the binding, the minimum suite, or `holds_prekey: false`. Each step expects `opened`, with the base64 `plaintext`, or a reason from [Opening](#opening). The cases cover:

- one, two and 16 recipients;
- payloads at the bucket edges;
- each part of the binding changed;
- a recipient dropped, and a wrapped key or the content altered;
- wrong padding;
- truncation, a trailing byte and the version;
- an unknown suite;
- counts of 0 and 17, and counts that disagree with the entries;
- unsorted or duplicate recipients;
- the ids `node-Z` and `node-a`, which sort one way as bytes and the other as case-insensitive text: the byte order opens and the other is refused;
- recipient ids holding a space or the byte `0x7F`;
- a short encapsulation, a short wrapped key, and content that is not a whole number of buckets.

Sealing is randomized, so check an implementation by opening these boxes, and by sealing boxes that these rules open. Never compare sealed bytes. The binding's encoding is deterministic, so compare it byte for byte.

[`spec/vectors/prekey.json`](../../spec/vectors/prekey.json) holds:

- a production `verifier` block: fleet id, `now`, the longest lifetime, console-only permissions, the genesis anchor, and `rosters` to accept in order. The last of those rosters is the submitter's; the second raises the epoch to 2.
- an `objects` map;
- the cases.

Run each case with that roster and its epoch as the highest epoch seen. Each step expects `accepted`, with the hex `content_hash`, or a reason from [Prekeys](#prekeys). One case reads the same prekey twice and then a mirrored copy; all three are accepted, since nothing is recorded.

The Swift tests regenerate both files with new throwaway keys, as described in [signed-object.md](signed-object.md#test-vectors). A file is left untouched while its cases are unchanged and still pass.

[`spec/vectors/xwing.json`](../../spec/vectors/xwing.json) pins the KEM that boxes and sessions use, X-Wing as [draft-connolly-cfrg-xwing-kem-06](https://datatracker.ietf.org/doc/html/draft-connolly-cfrg-xwing-kem-06) defines it: the revision CryptoKit and swift-crypto document their `XWingMLKEM768X25519` as implementing. Each case gives a 32-byte seed and the 1216-byte public key it expands to, and a 1120-byte ciphertext and the 32-byte shared secret it decapsulates to, `ss` as the draft names it. The cases are:

- the draft's three test vectors, byte for byte, each with its 64-byte encapsulation seed, so that an implementation that can fix its encapsulation randomness also checks what it encapsulates;
- three made by the engine: a fresh key and an encapsulation to it, both by CryptoKit;
- an implicit rejection: the first draft case's ciphertext with its first byte flipped, which decapsulates to the 32-byte secret given, not to an error.

CryptoKit cannot fix its encapsulation randomness, so the engine checks each case by expanding the seed and decapsulating. Of each draft case it also checks the ciphertext's X25519 share, which the encapsulation seed's last 32 bytes give, and it checks the draft cases' bytes against a SHA-256 of the draft's own file. The writer test needs the draft's `spec/test-vectors.json`, named by `CEREBRYTE_XWING_DRAFT_VECTORS`, and leaves the file untouched while its cases are unchanged and still pass.
