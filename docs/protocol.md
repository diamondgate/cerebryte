# Protocol

Status: designed. Implemented in `CerebryteProtocol`: the composite signature primitive (checked against the RFC 10073 test vectors), signed objects with freshness and replay checks, roster verification and catch-up, and roster checkpoints, by which nodes measure how current their roster is. The byte layout, verification order and rejection reasons are specified in [spec/signed-object.md](spec/signed-object.md), with JSON test vectors (including negative cases) in [`spec/vectors/`](../spec/vectors/); the roster body is specified in [spec/roster.md](spec/roster.md). The job objects are specified in [spec/job-spec.md](spec/job-spec.md). Sealed boxes and prekeys are specified in [spec/sealed-box.md](spec/sealed-box.md): every job payload is sealed by its submitter to the nodes that may run it, and opened only by them. Enrollment is implemented in `CerebryteEnrollment`, specified in [spec/enrollment.md](spec/enrollment.md): the coordinator routes it, and worker nodes enroll, approved for now by the development tooling's authority; the console's approval is not built yet. The session library is implemented in `CerebryteSession`, specified in [spec/session.md](spec/session.md): the signed handshake, the two contexts and the frames. The coordinator serves sessions over its API, and answers reads only inside one; the initiator's side is built in `CerebryteSessionClient`, and the `cerebryte` command-line client opens one session per command ([cli.md](cli.md)).

## Encryption termination

End-to-end encryption ends at the verifier that acts: a worker, the vault or the session proxy. The coordinator and any relay route ciphertext.

The coordinator also reads a signed scheduling header: class, labels, resources, priority, retry safety, expiry and submitter, and the recipient list of the sealed payload. It never sees job bodies, parameters, leases or logs. It checks signed job specs and cancels as a courtesy; the workers and the vault that act on them always re-check. It also evaluates the signer's grants for claims, starts, heartbeats, results, cancels and status reads ([spec/grants.md](spec/grants.md)): scheduling-plane control only ([permissions.md](permissions.md#x-cerebryte-authz)).

Logs stay on the worker that ran the job and are served from there. The coordinator holds only signed log heads.

## Building blocks

No bespoke crypto. Every cryptographic primitive comes from CryptoKit on Apple platforms or swift-crypto (BoringSSL) elsewhere; first-party code only builds message representatives, concatenates components and applies encoding policy.

| Block | Construction |
|---|---|
| Signed object | Composite ML-DSA-65 + ECDSA P-256 as in RFC 10073. Both must verify. |
| Sealed box | HPKE (RFC 9180) with the X-Wing hybrid KEM (ML-KEM-768 + X25519), to each recipient's signed prekey. See [spec/sealed-box.md](spec/sealed-box.md). |
| Session | Two HPKE contexts set up by a signed three-message handshake. See [spec/session.md](spec/session.md). |

Framing is first-party, laid out COSE-shaped so a post-quantum COSE profile can be adopted later as a new protocol version. See [spec/signed-object.md](spec/signed-object.md).

## Suite

| Purpose | Choice |
|---|---|
| Identity and signatures | ML-DSA-65 + ECDSA P-256, Secure Enclave-held on Macs; software keys with the same wire format elsewhere. |
| Envelope and leases | HPKE, X-Wing KEM, HKDF-SHA256, AES-256-GCM, to fresh per-session keys signed by the identity keys. |
| Vault at rest | See [vault.md](vault.md). |
| Break-glass | age post-quantum recipient. |

Wire-format details:

- Hybrid signatures follow the RFC 10073 composite construction exactly (`MLDSA65-ECDSA-P256-SHA512`), including its DER encoding of the ECDSA half, so they can be checked against the RFC's test vectors. Both halves must verify.
- Low-S is deliberately not enforced: RFC 10073 does not require it, and its own test vectors include a high-S ECDSA half. Signatures are therefore malleable: an ECDSA half `(r, s)` can be replaced by its mirror `(r, n − s)`, and halves of two signatures over the same message recombine.
- **Signature bytes are never an identifier.** They are never used as, or hashed into, replay or deduplication keys, journal or log-head chain links, content addresses or cache keys. Those commit to the signed content and use the signed unique id or the session counter.
- Encodings are canonical: a public key or ECDSA half must re-encode to exactly the bytes received, or it is rejected as malformed (stricter than RFC 10073 §4 requires).
- The application context is at most 255 bytes (RFC 10073 §3.2), which bounds object-type names used for domain separation.
- ML-DSA signing is hedged, so test vectors are checked by verifying, not by byte comparison.
- Domain separation: the object type goes into the composite signature's context string (RFC 10073 places its own label in the ML-DSA context).
- Exchange 32-byte X-Wing seeds; do not rely on HPKE DeriveKeyPair.
- X-Wing keys are software-only (the Secure Enclave has no X25519), matching fresh per-session keys.
- A suite identifier is carried from day one because X-Wing and the HPKE hybrids are still IETF drafts.
- No in-band suite negotiation. Suite and version floors live in the roster.
- No downgrades: minimum engine version and minimum crypto suite are recorded in the journal and nodes refuse anything lower. Verifiers accept the current and previous minor protocol version and upgrade before submitters.
- Software-held post-quantum keys (Linux workers, phones without hardware support) are allowed with a visible protection record and a default ceiling.

Signature use: each session starts with a signed handshake; reads and streams use session counters; every state-changing or journaled operation is signed individually, and travels inside a session too. The coordinator refuses a signed operation outside a session as `session_required`, but for enrollment, which comes before a session, and five whole signed objects it answers either way: the directory read, a roster, a roster checkpoint, a clock reset and a relay admission record ([spec/session.md](spec/session.md#use)).

## Design note: signature malleability

**The quirk.** An ECDSA signature is a pair of numbers `(r, s)`. Because of a symmetry in elliptic-curve arithmetic, if `(r, s)` is valid for a message then so is `(r, n − s)`, where `n` is the curve order. Anyone can compute that mirror from a public signature, without the private key. It does not allow forging a signature on a different message or changing a signed message: it is a second valid spelling of the same signature. The two spellings are called *low-S* (`s` in the lower half of the range) and *high-S*.

**Why it has mattered elsewhere.** Bitcoin originally identified a transaction by a hash that included its signature. An attacker could mirror the signature on a pending transaction and rebroadcast it: the payment was identical and valid, but its transaction ID changed, and software that tracked payments by ID could believe a payment had failed and send it again. Bitcoin and Ethereum fixed this by accepting only low-S signatures, so each signature has exactly one valid spelling.

**What Cerebryte does instead.** Cerebryte verifies signatures exactly as RFC 10073 specifies, which accepts both spellings; the RFC's own test vectors include a high-S signature. Requiring low-S would break conformance with the standard, and because the platform signing libraries produce high-S signatures roughly 40% of the time, it would force signers to retry. For keys protected by Touch ID that would mean a second touch on many approvals. Instead, the design removes the condition that made malleability dangerous:

- Every signed object carries a unique id, issued-at and expiry *inside* the signed content. Replay protection and deduplication use that id (or, inside a session, the session counter).
- Journal chain links, log heads, content addresses and cache keys commit to the signed content, never to signature bytes.

A mirrored or recombined signature therefore verifies, but it carries the same unique id as the original and is rejected as a replay. It changes nothing any part of the system relies on.

**The rule for contributors.** Never use signature bytes as, or hash them into, an identifier of any kind. Tests document that mirrored signatures and recombined halves verify, so a change that starts relying on signature uniqueness has no hidden safety net. If a future feature genuinely needs a unique signature encoding, raise it as a design change; do not add a low-S check to the verifier on its own.

## Replay and freshness

- Interactive traffic: counters inside the encrypted session.
- Durable objects (job specs, lease requests, roster changes): a journaled unique id and expiry.
- Rosters are the exception to expiry: a roster is accepted for its place in the chain, however old, so an offline node can catch up. How current a node's roster is, is measured by vault-signed checkpoints ([spec/roster.md](spec/roster.md#acceptance-and-catch-up), [permissions.md](permissions.md#roster-staleness)).
- The verifier's clock decides, with a tolerance of plus or minus 120 s.
- Default job-spec validity is 24 hours; 15 minutes for deploy.
- Every signed request carries a fleet id, unique id, expiry and a reserved epoch field.
- Clock offset is measured continuously from signed heartbeats, with a metric and alert. Nodes outside tolerance are refused. Node bootstrap verifies time sync.

## Job objects and transport

Job specs, cancels, claims, starts, heartbeats and results are signed objects ([spec/job-spec.md](spec/job-spec.md)), each sent as its exact bytes with media type `application/vnd.cerebryte.signed-object`. A job spec's body has two parts: `schedule`, which the coordinator reads to place the job, and `payload`, a [sealed box](spec/sealed-box.md) it passes unread to the recipients named in the box, and offers to no other node. Job specs and cancels are addressed to the audience `workers`, because the worker re-verifies them; the node's own objects are addressed to `coordinator`.

Workers pull work by long-polling: a claim waits up to 25 seconds for a job that fits. Server-sent events are not used.

## Releases

Nodes verify a hybrid-signed (ML-DSA-65 + P-256) release manifest against release keys pinned in the roster before installing. Vault-node upgrades need Touch ID at the vault. Git tag signatures are for humans, not what nodes trust. At least two release keys should be pinned; setup warns if only one is.

## Enrollment

The wire format, checks and reasons are in [spec/enrollment.md](spec/enrollment.md).

- The authority is whoever signs rosters: the vault with its console in production, the development key in a development fleet.
- A single-use token is issued for exactly what the new identity will hold. Approval may narrow that, never widen it. The authority keeps only the token's hash.
- The operator carries a one-line bundle to the device (a QR code later): the fleet, the SHA-256 of the authority's identity key, the token and an address hint.
- Device keys are created in the device's own secure hardware. Software keys are possible by explicit option only, and are recorded as such in the roster.
- The coordinator stores and forwards enrollment messages. It reads none of them and decides nothing. The device checks the authority's key and signed enrollment prekey against the bundle, and seals its request to that prekey.
- A 12-word fingerprint covers the authority's key, the console's presence key, and the device's id, kind and keys. The device shows all 12 words and the authority only the first six. The operator compares those six on both screens, types the last six shown on the device, then approves with Touch ID. The words, shown or typed, are never logged.
- v1: over the local network or the operator's VPN only. No enrollment completes over a relay, phones included.
- A device that confirms remotely (over SSH, or with no console session), or that holds a software key, is capped at the lowest ceremony level, with no vault role. Anything higher needs the device's own console and hardware keys.
- Approval adds the identity to the next roster, and revokes the identity it replaces in the same version.
- The response is signed by the key the bundle pinned and sealed to the request's reply key. It carries the trust and the roster chain. The device adopts nothing until the chain verifies from that trust to a head that names the authority and lists the device exactly. It then leaves enrollment with its genesis anchor: the vault node's id and full identity public key, and the console's id and full presence public key ([spec/roster.md](spec/roster.md#genesis-anchor)).
- A key is never replaced in place: a replacement enrolls under a new id ([spec/enrollment.md](spec/enrollment.md#replacement)).
- Enrollment events will use the journal's signed, hash-chained framing. Each approved enrollment is already a signed, hash-chained roster version.

```mermaid
%%{init: {"sequence": {"diagramMarginX": 160}}}%%
sequenceDiagram
  participant O as Operator
  participant VC as Vault console
  participant C as Coordinator
  participant D as New device
  O->>VC: create single-use enrollment token
  VC-->>O: bundle with the vault key's hash
  O->>D: provide bundle
  D->>D: create keys in secure hardware
  D->>C: sealed enrollment request<br/>over LAN or VPN
  C->>VC: waiting request
  VC-->>O: show the first six words
  D-->>O: show all 12 words
  O->>VC: type the last six from the<br/>device, approve with Touch ID
  VC->>VC: add identity to the next<br/>signed roster
  VC->>C: vault-signed response,<br/>sealed to the device
  D->>C: fetch the response
  D->>D: verify the chain, then adopt
```

## Push notifications

Pushes carry only a category and a random reference. The app never acts on a push. Encrypted rich notifications are a later feature.

## Assurance plan

1. A formal model of the handshake before remote access via the relay is enabled.
2. An outside review before a public 1.0.

## Open questions

- Web-client post-quantum signing.
