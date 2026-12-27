# Relay

Status: the `relay-admission` record is implemented in `CerebryteProtocol` (`RelayAdmission`, `RelayAdmissionVerifier`), with test vectors in [`spec/vectors/relay-admission.json`](../../spec/vectors/relay-admission.json). The coordinator takes and holds one ([The coordinator](#the-coordinator)); no relay exists yet, so it forwards it to none.

A fleet's relay is named by the roster's `relay` record, and each identity's `relay` mark says what it may use the relay for ([roster.md](roster.md#relay)). What a relay sees is in [session.md](session.md). It carries ciphertext and the handshake, and holds no authority: every verifier checks each object against its own roster, whatever the relay admitted.

## Admission

A `relay-admission` record is the vault's list of the identities the relay admits: those the roster marks for it, as the roster stands. It is signed unattended, as a checkpoint is, so the vault can keep it current without a console touch. It conveys whom to admit, never authority.

| Field | Value |
|---|---|
| Object type | `relay-admission` |
| Audience | `relay:<id>`, where `<id>` is the current roster's `relay` record id |
| Signer | Production: a vault node named in the current roster's `vault_nodes`, with its identity key and no presence signature. Development: the development key alone |
| Header roster version | The current roster's version |
| Header epoch | That roster's epoch |
| Lifetime | At most 86 400 seconds (24 hours) |
| Body | Strict I-JSON `{"identities": [entry]}`, at most 1 MiB (1 048 576 bytes) |

The body follows the signed-body rules of [roster.md](roster.md): I-JSON checked on the exact bytes, ASCII member names, integer numbers, no unknown member (`unknown_field`) and no missing one (`malformed_body`). `identities` holds at most 256 entries. A roster marks at most 256 identities ([roster.md](roster.md#relay)), so a current roster's projection never exceeds the limit. Each entry is exactly:

| Member | Type | Rule |
|---|---|---|
| `id` | string | The identity's roster id, a token |
| `identity_key` | base64 ([canonical](signed-object.md#conventions)) | The identity key's `public_key`: the bare 2017-byte RFC 10073 composite key, without its protection record |
| `uses` | array of strings | The identity's relay mark without `serve`: `client`, `route` and `push`, each at most once, in that order, never empty |

Entries are sorted by id, comparing the UTF-8 bytes as unsigned values, a shorter id before any id it starts; no two ids are the same.

**Projection.** A record lists exactly the identities of the current roster that carry a relay mark other than `serve` alone, have status `active` and are not past their `expires` at the record's `issued_at` (valid through that second): for each, its id, its identity key and its mark without `serve`, and nothing else from the roster. `serve` is never admitted to a relay. An empty list is valid and admits no one. Entries carry no expiry, so an identity whose `expires` passes while a record lists it stays admitted until the record is replaced or expires; the relay only carries its traffic, and every verifier still refuses its objects.

A holder verifies a record in this order and stops at the first failure:

1. The holder's current roster was accepted under its own trust mode (`trust_mode_mismatch`), and has a `relay` record (`no_relay`).
2. Every signed-object check, against that roster: signatures, fleet, audience, epoch, lifetime, `not_yet_valid`, `expired`, replay, then the signer's standing. A record naming a newer roster version than the holder's is `roster_stale`; the development key under production trust is `development_signer_not_accepted`; a presence signature by another identity is `presence_signer_mismatch`. A record naming another roster version than the holder's that fails any of these once its signatures verified (for one naming a newer version, once every signer is in the holder's roster) is refused for the roster it names instead: an older version is `roster_not_current`, a newer one `roster_stale`. A genuine record of another roster fails for what changed since, such as the relay id in its audience or its signer's status, and is refused as the copy or the early arrival it is.
3. The roster version it names: an older version than the current one is `roster_not_current`, since a record is never checked against an older roster of the chain, and the current roster may no longer name its signer among `vault_nodes`.
4. The signer, as in the table; a presence signature, or any other signer, is `signers_not_authorized`.
5. The body: `body_too_large`; `malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field`; then `too_many_identities`; then each entry in order: `invalid_name` for an id that is not a token, `duplicate_name` for the id before it again and `identities_not_sorted` for one that sorts before it, `malformed_key`, then `invalid_relay_use`, which also refuses an entry listing `serve`. An unknown use, and an `identity_key` that is not a string, are `malformed_body`.
6. The epoch it names: the current version under another epoch is `roster_mismatch`.
7. The list: anything but the projection of the current roster at the record's `issued_at` is `admission_mismatch`.
8. The record held, as [Ordering, repeats and conflicts](#ordering-repeats-and-conflicts) says: `stale_admission`, `admission_conflict`.

| Reason | Status | Refused when |
|---|---|---|
| (request size) | 413 `body_too_large` | At the coordinator, a request over 1 MiB and 64 KiB, before anything of it is checked: the signed object around the largest body |
| `trust_mode_mismatch` | 403 | The current roster was accepted under the other trust mode |
| `no_relay` | 409 | The current roster has no `relay` record |
| `signers_not_authorized` | 403 | Not signed as the table says |
| `body_too_large` | 400 | The body is over 1 MiB |
| `malformed_body`, `duplicate_member_name`, `non_ascii_member_name`, `non_integer_number`, `unknown_field` | 400 | The body is not strict I-JSON of the record's shape |
| `too_many_identities` | 400 | More than 256 entries |
| `invalid_name`, `duplicate_name`, `identities_not_sorted` | 400 | An entry's id is not a token, repeats the one before it, or sorts before it |
| `malformed_key` | 400 | An `identity_key` is not a composite public key |
| `invalid_relay_use` | 400 | A `uses` is empty, out of order, repeats a use or lists `serve` |
| `roster_not_current`, `roster_mismatch` | 409 | It names an older roster, or the current version under another epoch |
| `admission_mismatch` | 409 | The list is not the projection of the current roster |
| `admission_conflict`, `stale_admission` | 409 | Against the record held |

The signed-object reasons keep the statuses roster publication gives them ([job-queue.md](job-queue.md#rosters)): 400 for structure and times, 401 for the signatures, 403 for fleet, audience, epoch and the signer's standing, 409 for `replayed`, and 503 for `roster_stale` and `replay_store_unavailable`. A record whose signer has left the current roster stays `unknown_signer` (401), whatever roster it names, since its signatures cannot be checked.

### Ordering, repeats and conflicts

A holder keeps one record, written in one transaction with its replay record. Records are ordered by the roster version they name, then by `issued_at`:

- A higher pair than the held record's replaces it.
- A lower pair is refused as `stale_admission`, so what is admitted never moves backwards.
- The held pair with the held content hash is a repeat: answered as accepted, it changes nothing. Signature bytes are never compared, so a copy with a mirrored ECDSA signature, or recombined halves, is a repeat too. A copy is first refused as `replayed`, then checked again with every check, except that the replay store must hold it ([signed-object.md](signed-object.md#verification)). A recorded copy of a record no longer held is not a repeat: an older copy is `stale_admission`, a copy of a record of a roster no longer current `roster_not_current`, and only a copy of a record the holder dropped without holding an older one in its place, as the coordinator's quarantine drops one dated ahead, stays `replayed`.
- The held pair with another content hash is `admission_conflict`: under a genuine vault signature, two records claim the same moment.

A refusal after the signatures verified raises an alert, since a key the roster names made the record, except where the record could be a copy of a genuine one, which anyone holding it can send. `roster_not_current` and `stale_admission` raise none, and neither does `not_recorded`, a repeat the replay store does not hold. `replayed`, `expired`, `stale_epoch` and `signer_expired` raise none when the record is signed as the current roster's records are (by one of its vault nodes alone, or the development key alone under development trust) and names that roster's epoch, and one otherwise, since no genuine record is signed so. A record naming an older roster raises none whoever signed it, since the verifier checks against the current roster alone and cannot tell whether that roster's `vault_nodes` named its signer; a holder that keeps the roster chain, as the coordinator does, may apply a copy test of its own. The coordinator raises one naming an older roster unless one of that roster's vault nodes signed it alone (the development key under development trust), at the epoch of the stored roster it names, and issued it no later than 120 s after the next roster was issued: the vault signs a record with every roster, so its key signs no genuine record of a roster after that, and a vault node no longer trusted that signs one is raised. `roster_stale` raises one once every signer is in the holder's roster, as for a checkpoint ([roster.md](roster.md#checkpoints)). So `admission_mismatch` and `admission_conflict` raise one, but only once the signatures verify: a forged record raises none, whatever pair it names. Anything refused before the signatures verified raises none either ([operations.md](../operations.md#observability)).

### The coordinator

The coordinator takes a record through `PUT /relay/admission` (`publishRelayAdmission` in the API description), signed by the vault as the table says, and is a holder as above. It is answered on the direct listener, inside a session or outside one, and never through a relay (`session: optional`, `transport: direct`; [session.md](session.md#use)); outside a session its check takes one of the coordinator's verifications and charges no identity's budget ([operations.md](../operations.md#rate-limits)). The answer gives the relay id, the roster version, `issued_at`, `expires_at`, the content hash, how many identities it admits and whether it was accepted under the development key, the same for a record kept and a repeat. It keeps the record held, exact bytes, in its database in one slot (queue migration 12), and verifies it again at every start against the roster it loads: one that fails, or names another roster, is dropped and raised. Adopting a newer roster drops it in the same transaction, and the quarantine after a reset of the coordinator's clock drops one issued more than 120 s after the new time. An expired record is held until one replaces it. The exact bytes of the record held, sent again while they would verify as a repeat, are answered so before any check of their signatures, and take no verification; any other bytes, a copy with other signature bytes included, are checked in full. `relay_admission_stale` is raised when the current roster names a relay and no unexpired record is held, but not for the 120 s after the first roster naming a relay adopted since a record was last held: the vault signs a record with every roster and publishes it after the roster. A clock set back during those 120 s starts them again from the time it then shows. Adopting more rosters without a record does not put the alert off, and one already raised stays raised across them until an unexpired record is held. Nothing reads it from the coordinator yet: it is held for the relay. In a development fleet, `cerebryte-dev relay admission sign` signs and publishes one, and `cerebryte-dev fleet set-status` does so with every roster it writes that names a relay ([getting-started.md](../getting-started.md#sign-relay-admission-records)). Its metrics, alerts and log lines are in [operations.md](../operations.md#coordinator-metrics).

[`spec/vectors/relay-admission.json`](../../spec/vectors/relay-admission.json) holds a verifier block whose `rosters` and `development_rosters` are each accepted in order, the cases, and `projections`: for a roster and a time, the ids of the list a record issued then must carry, an empty one included, and its body as base64, to compare as decoded entries rather than bytes. A case runs against its own `roster`, or the last of its trust's chain, with no record held; each refused step says whether it raises an alert, and a case's `held`, where present, names the object whose record is held after its steps. Each entry of `groups` has a production chain and genesis anchor of its own, accepted the same way, cases run against it, and optionally `projections` of its own rosters; the `roster-changes` group sends records of one roster to holders of another, across changes of the relay id and of a vault node's standing. They include a mirrored copy answered as a repeat and a forged record naming the held pair, which raises no alert ([signed-object.md](signed-object.md#test-vectors)). The `serve` group's projection drops `serve`, and its records listing it are refused.
