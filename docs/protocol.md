# Protocol

Status: designed. The composite signature primitive is implemented in `CerebryteProtocol` and checked against the RFC 10073 test vectors; the rest is not yet implemented. The written envelope spec and JSON test vectors (including negative cases) are still to be produced and will live in this repo.

## Encryption termination

End-to-end encryption ends at the verifier that acts: a worker, the vault or the session proxy. The coordinator and any relay route ciphertext.

The coordinator also reads a signed scheduling header: class, labels, resources, priority, retry safety, expiry and submitter. It never sees job bodies, parameters, leases or logs. It may check signatures as a courtesy; verifiers always re-check.

Logs stay on the worker that ran the job and are served from there. The coordinator holds only signed log heads.

## Building blocks

No bespoke crypto. Every cryptographic primitive comes from CryptoKit on Apple platforms or swift-crypto (BoringSSL) elsewhere; first-party code only builds message representatives, concatenates components and applies encoding policy.

| Block | Construction |
|---|---|
| Signed object | Composite ML-DSA-65 + ECDSA P-256 as in RFC 10073. Both must verify. |
| Sealed box | HPKE (RFC 9180) with the X-Wing hybrid KEM (ML-KEM-768 + X25519). |
| Session | Two HPKE contexts set up by a signed three-message handshake. |

Framing is first-party, laid out COSE-shaped so a post-quantum COSE profile can be adopted later as a new protocol version.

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

Signature use: each session starts with a signed handshake; reads and streams use session counters; every state-changing or journaled operation is signed individually.

## Replay and freshness

- Interactive traffic: counters inside the encrypted session.
- Durable objects (job specs, lease requests, roster changes): a journaled unique id and expiry.
- The verifier's clock decides, with a tolerance of plus or minus 120 s.
- Default job-spec validity is 24 hours; 15 minutes for deploy.
- Every signed request carries a fleet id, unique id, expiry and a reserved epoch field.
- Clock offset is measured continuously from signed heartbeats, with a metric and alert. Nodes outside tolerance are refused. Node bootstrap verifies time sync.

## Releases

Nodes verify a hybrid-signed (ML-DSA-65 + P-256) release manifest against release keys pinned in the roster before installing. Vault-node upgrades need Touch ID at the vault. Git tag signatures are for humans, not what nodes trust. At least two release keys should be pinned; setup warns if only one is.

## Enrollment

- A single-use token from the vault console, in a QR or text bundle that carries the vault key's fingerprint.
- Device keys are created in the device's own secure hardware.
- A 12-word fingerprint is shown on both screens. The operator types the last group, then approves with Touch ID.
- v1: over the local network or the operator's VPN only. No enrollment completes over a relay, phones included.
- Headless nodes may confirm the fingerprint over SSH only when capped to the lowest secret level; anything higher needs the node's own console.
- Enrollment events use the journal's signed, hash-chained framing.

```mermaid
sequenceDiagram
  participant O as Operator
  participant VC as Vault console
  participant D as New device
  O->>VC: create single-use enrollment token
  VC-->>O: QR or text bundle with vault key fingerprint
  O->>D: provide bundle
  D->>D: create keys in secure hardware
  D->>VC: enrollment request over LAN or VPN
  VC-->>O: show 12-word fingerprint
  D-->>O: show 12-word fingerprint
  O->>VC: type last group and approve with Touch ID
  VC->>VC: add identity to signed roster and journal
  VC-->>D: signed roster
```

## Push notifications

Pushes carry only a category and a random reference. The app never acts on a push. Encrypted rich notifications are a later feature.

## Assurance plan

1. A formal model of the handshake before remote access via the relay is enabled.
2. An outside review before a public 1.0.

## Open questions

- Web-client post-quantum signing.
- Queue/worker transport: long-poll versus SSE.
