# Permissions

Status: designed, not yet implemented.

## Grants

Authority is a list of grants in the signed roster. A grant is a permission, a scope and a condition. Verifiers check grants, never role names.

The condition applied is the strictest of three: the permission's floor, the tier's ceremony level and the grant's own condition. A roster can tighten, never loosen.

## Roles

A role is a named list of grants.

| Role | Notes |
|---|---|
| operator-admin | Built in. |
| operator-submit | Built in. Additional operators get submit-level roles only. |
| client | Built in. |
| agent | Built in. Coding agents and the MCP server get their own identity, limited to job classes without secrets. |
| custom | Operator-defined, fine-grained, edited only at the vault console. |

Built-in roles are written out in full in the roster, so any change to what a role allows is a visible change the operator approves at the vault console. Console-only permissions can never be bound to a remote identity. Workers hold their own entitlements (which job classes and tiers they may receive), checked by the vault on every lease.

## Ceremony levels

Operators name their own secret tiers and assign each one of four ceremony levels.

| Level | Requires |
|---|---|
| `auto` | Nothing beyond the grant; auto-lease while unsealed. |
| `touch` | Touch ID on the submitting device. |
| `template` | Submission only through a template or session type registered at the vault console. Submitters fill typed parameters. |
| `deploy` | A template plus an open deploy window. |

Lower tiers can be submitted directly (with Touch ID on the submitting device above the lowest tier). The highest tiers can be used only through templates registered at the vault with Touch ID.

## Console-only operations

These can never be granted remotely, whatever the role:

- seal and unseal
- Touch ID approvals
- roster and policy changes
- enrollment approval (with fingerprint comparison)
- reinstatement and final revocation
- secret writes to tiers above `touch`

Requests that need presence at the vault wait as pending and are approved from the vault console.

## Invariants roles cannot override

- The deploy tier's Touch ID requirement.
- Public-repository code never runs on a vault node.
- The highest tiers and the LLM-agent job class never cache leases.
- LLM-agent jobs never receive secret values.
- Console-only operations stay console-only.

## Revocation and suspension

- Any device of the same owner can suspend another immediately.
- Reinstatement and final revocation are console-only.
- An operator identity can request revocation remotely.

## Roster staleness

Nodes refuse new work when their last vault-signed roster is older than a bound.

| Work | Default bound |
|---|---|
| Secret-bearing | 15 minutes |
| Other | 24 hours |

Workers trust a signed roster of identities and roles, not a single pinned coordinator key.

## Images

Images for secret-bearing job classes must be built by the fleet's own build job from a recipe in the repo, verified by digest against a signed build record. Other classes may use any digest-pinned image. Changes are journaled with rollback.

## Supervised agent sessions

Supervised sessions use short-lived session certificates signed by the operator's presence key. Live approval of a denied call covers read endpoints only. Fleet agents may operate on production systems only through these controls.

A session certificate names the fleet, the session, the session type (registered at the vault console) and its hash, the parent operator, the agent identity, a fresh session key and the roster version. It expires no later than the session type's maximum (default 2 hours) and is never renewed: a new session needs a new touch. It ends early on `sessions.end`, proxy restart, vault seal, or suspension of the operator, agent or proxy host. The session's key stays in the proxy; the agent holds only its channel to the proxy.

## `x-cerebryte-authz`

Every operation in the OpenAPI spec declares its required permission with the `x-cerebryte-authz` extension. The enforcement table and the permissions reference are generated from the spec, guarded by tests and a reviewed golden file. No spec exists yet.

## Open questions

- Succession for the single operator runs through the offline recovery path; details are in [vault.md](vault.md).
- Exact permission names and the full built-in role contents are not yet defined.
