# Vault

Status: designed, not yet implemented.

The vault is first-party policy code around vetted crypto primitives (CryptoKit, libsodium). There is no external secrets product. It targets a single-operator fleet.

## Key hierarchy

- Vault keys are created by the vault itself, inside its system service, at enrollment. They are never created elsewhere and handed over, and never extractable.
- Per-secret data keys (AES-256-GCM) are wrapped by one key-encryption key (KEK) per secret tier.
- Each tier KEK is wrapped separately to each vault node's Secure Enclave keys: a hybrid of ML-KEM-1024 and P-256.
- The highest tier has its own KEK behind a biometric-only ACL (no password fallback).
- Secrets are stored as envelope-encrypted rows in SQLite.

```mermaid
flowchart TD
  SE["Secure Enclave keys per vault node: ML-KEM-1024 and P-256"]
  KEK1["Tier KEK: lower tier"]
  KEK2["Tier KEK: higher tier, biometric-only ACL"]
  KEK3["Tier KEK: deploy tier, always Touch ID"]
  DK["Per-secret data keys: AES-256-GCM"]
  S["Secret values"]
  BG["Break-glass export: age post-quantum recipient"]
  SE --> KEK1
  SE --> KEK2
  SE --> KEK3
  KEK1 --> DK
  KEK2 --> DK
  KEK3 --> DK
  DK --> S
  KEK1 -.-> BG
  KEK2 -.-> BG
```

Deploy-tier keys are excluded from the break-glass export (see below).

### Key handling rules

- Secure Enclave keys are bound to the device, not the calling binary. Any process running as the same user can use a readable key blob. Defaults for every install: the vault runs as a dedicated macOS user, key blobs are mode 0600, and the high tier has a biometric-only ACL. This works with ad-hoc and self-built binaries.
- Optional hardening: bind keys to the Team ID that signed the running build, read at startup. Never bind to a fixed Team ID. Switching between builds from different signers uses a documented re-key path.
- Every stored key carries a type tag checked before loading, because loading a blob as the wrong key type crashes the process uncatchably. The Secure Enclave does not enforce P-256 signing versus key-agreement purpose, so the code must.
- A system LaunchDaemon cannot use keys created in a login session, and the reverse. The vault creates its keys from inside its own system service. Daemon-created keys keep working after an unattended reboot, before anyone logs in (tested with FileVault authrestart).

## Unseal classes

Each tier is wrapped in one of two classes. This is an operator setting per tier.

| Class | Behavior after reboot |
|---|---|
| Touch ID required (default for every tier on new installs) | Sealed until unlocked at the vault keyboard. |
| Unattended | Unseals automatically. |

- Changing a tier's class is possible only at the vault Mac, requires Touch ID, and is written to the audit log.
- The deploy-credential tier is always Touch ID required, with no override.
- For unattended tiers, "sealed" is enforced by vault software, not by the Secure Enclave, since root on a vault Mac can use those keys. FileVault protects a powered-off machine.

## Touch ID rules

- Only the vault service raises Touch ID prompts. Callers never do.
- The vault writes the prompt text itself from the request it has verified (action, target, requester). Caller-supplied text is never shown.
- Touch ID proves presence at the sensor, not where a request came from. A remote SSH session as the same user can raise the prompt on the local console, and a touch there produces a valid signature. So there are no remote logins into the vault's own account, and nodes restrict SSH to named accounts (`AllowUsers`).
- Requests needing presence wait as pending and are approved from the vault console. The vault never raises a prompt on its own.
- Possible later option: a vault approval UI showing full request details beside the system prompt.
- Macs that may hold the deploy tier or be promoted need their own Touch ID keyboard, not one shared through a KVM.

## Deploy windows

The deploy-credential tier always requires Touch ID. One touch opens a deploy window.

| Setting | Value |
|---|---|
| Default length | 1 hour |
| Configurable | yes, with Touch ID at the vault |
| Hard maximum | 8 hours |
| Scope | optionally one template and target |
| Ends early | on seal, from the vault console, or on reboot |

Every token minted in a window is logged against the touch that opened it. Provider credentials are mint-don't-store where supported: a sealed long-lived parent token issues short-TTL, narrowly scoped child tokens per job, so a captured token is nearly worthless.

## Standby and promotion

- A fleet may have a single vault node.
- Larger fleets can add a sealed standby. It holds its own wrapped copies of the vault keys and a verified copy of the journal, and stays sealed until the operator promotes it at its own keyboard. Only the primary writes.
- A standby holds lower tiers unattended and higher tiers only in the Touch ID class, unlocked at promotion.
- Unattended failover is not built; it is a possible later option.

## Epochs and journal

- The journal is signed and hash-chained. It replicates over the control API, never by copying database files.
- Changes to secrets, policy and the identity roster wait for the standby's acknowledgment.
- Lease-grant records do not wait by default. Workers hold signed receipts that are replayed after a switchover. An operator setting makes them wait, with the warning that a standby outage then blocks secret-bearing jobs.
- Every promotion starts a new epoch. Nodes refuse leases from older epochs. Signed requests carry a reserved epoch field.
- The journal also records the minimum engine version and minimum crypto suite. Retention is indefinite by default.
- The primary signs a roster checkpoint with its identity key every 5 minutes and with every roster, and publishes both to the coordinator ([roster.md](spec/roster.md#checkpoints)). A standby never does.
- When the roster names a relay, the primary also signs a relay admission record of it with its identity key every hour and with every roster, and publishes it to the coordinator ([relay.md](spec/relay.md#admission)). A standby never does.
- An append-only, hash-chained audit log records lease grants (names and metadata, never values).

## Recovery key and break-glass

Break-glass is an offline encrypted export in age post-quantum format (`age1pq1` recipient), held offline and deliberately not Secure Enclave-bound. It is refreshed on rotation.

| Item | Rule |
|---|---|
| Deploy-credential tier | Excluded; its parent token is re-created at the provider. |
| Other tiers | "Include in break-glass" setting, default on. |
| Offline recovery signing key | Hybrid post-quantum, stored inside the export, included by default. Its only power is approving a replacement vault node. Rotated after each use. |
| Opt-out | At setup or later, Touch ID-gated at the vault. |
| Manual re-enrollment at each node | Always available. |

Workers refuse the recovery key while the current vault is reachable. A node it approves is trusted only after a configurable delay (default 24 hours) unless confirmed at each worker.

## Leases

- Leases are sealed to a short-lived key that the requesting worker's identity signs, with a TTL. The worker's hardware-held identity key authenticates the request; the sealing key itself is a software key.
- They are delivered into job containers as environment variables or tmpfs. They are never written to disk, job specs, queue rows or logs.
- Leases are bound to the attempt number. A new attempt gets a new lease, the old one is revoked, and tokens minted from it are revoked at the provider.
- The vault checks the worker's entitlements (which job classes and tiers it may receive) on every lease.
- Lease caching on workers is off by default. It is an operator setting per tier. The highest tiers and the LLM-agent job class can never cache.
- Leased values and their encoded forms are scrubbed before logs leave a node.
- LLM-agent jobs never receive secret values.

## Secret age and rotation

Secret age is tracked, with an alert past a per-tier maximum age. Secret writes happen from the workstation with Touch ID for `auto` and `touch` tiers and are console-only above that. The break-glass export is refreshed on rotation.

## Personal-data flag on exports

Every production database registered as an export source carries a "contains personal data" flag, set at the vault console on registration, default "yes". Raw rows can be enabled for cloud-hosted agents only for exports whose source is flagged "no". A source flagged "yes" never yields raw rows to a cloud model, whatever the job-class setting. See [data-lifecycle.md](data-lifecycle.md).

## Open questions

- Whether keychain access groups work from a launchd daemon at all (they may need an app bundle and provisioning profile). To be tested with a real Developer ID certificate in M2.
- Secure Enclave behavior for biometric-only ACLs at the keyboard versus over SSH and Screen Sharing: confirmed that SSH can raise the prompt; remaining interactive tests are not recorded as complete.
- The post-quantum story for web clients.
