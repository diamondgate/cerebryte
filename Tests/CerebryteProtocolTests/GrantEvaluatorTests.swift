import Crypto
import Foundation
import Testing

@testable import CerebryteProtocol

// Grant evaluation (docs/spec/grants.md). Evaluation reads grants, bindings and key protection records, and key
// bytes only to compare a recorded presence key's digest, never to verify, so these rosters carry placeholder keys
// and the tests verify no signature.

// MARK: - Patterns

@Test(.timeLimit(.minutes(1))) func anExactEntryMatchesOnlyTheSameBytes() {
  #expect(ScopePattern.matches("build", pattern: "build"))
  #expect(!ScopePattern.matches("build-x", pattern: "build"))
  #expect(!ScopePattern.matches("buil", pattern: "build"))
  #expect(!ScopePattern.matches("Build", pattern: "build"))
}

@Test(.timeLimit(.minutes(1))) func aPrefixEntryMatchesEveryValueStartingWithItsPrefix() {
  #expect(ScopePattern.matches("build-x", pattern: "build-*"))
  #expect(ScopePattern.matches("build-", pattern: "build-*"))
  #expect(!ScopePattern.matches("build", pattern: "build-*"))
  #expect(!ScopePattern.matches("buildx", pattern: "build-*"))
  #expect(!ScopePattern.matches("Build-x", pattern: "build-*"))
  // A prefix is only a prefix: `build*` also covers `buildevil`, which is why operators end prefixes with `-`.
  #expect(ScopePattern.matches("buildevil", pattern: "build*"))
  #expect(ScopePattern.matches("build", pattern: "build*"))
}

@Test(.timeLimit(.minutes(1))) func aLoneStarMatchesEverything() {
  for value in ["a", "build", "*", "x*y", "~"] { #expect(ScopePattern.matches(value, pattern: "*")) }
}

@Test(.timeLimit(.minutes(1))) func aStarInTheValueIsNotAWildcard() {
  #expect(!ScopePattern.matches("build*", pattern: "build"))
  #expect(!ScopePattern.matches("*", pattern: "build"))
}

// MARK: - Subject and grants

@Test(.timeLimit(.minutes(1))) func aMatchingGrantAllows() {
  let roster = GrantRoster(
    roles: [role("reader", read())], identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("alice") == .allowed)
}

@Test(.timeLimit(.minutes(1))) func anIdentityWithoutTheGrantIsRefused() {
  let roster = GrantRoster(
    roles: [role("reader", read()), role("canceler", grant(.jobsCancel))],
    identities: [identity("alice", roles: ["canceler"]), identity("bob")])
  #expect(roster.read("alice") == .denied(.permissionNotGranted))
  #expect(roster.read("bob") == .denied(.permissionNotGranted))
}

@Test(.timeLimit(.minutes(1))) func anUnknownSubjectIsRefused() {
  let roster = GrantRoster(
    roles: [role("reader", read())], identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("mallory") == .denied(.unknownSubject))
}

@Test(.timeLimit(.minutes(1))) func aSuspendedRevokedOrExpiredSubjectIsRefused() {
  let roster = GrantRoster(
    roles: [role("reader", read())],
    identities: [
      identity("suspended", roles: ["reader"], status: .suspended),
      identity("revoked", roles: ["reader"], status: .revoked),
      identity("expired", roles: ["reader"], expires: now - 1),
      identity("last-second", roles: ["reader"], expires: now),
    ])
  #expect(roster.read("suspended") == .denied(.subjectNotActive))
  #expect(roster.read("revoked") == .denied(.subjectNotActive))
  #expect(roster.read("expired") == .denied(.subjectNotActive))
  #expect(roster.read("last-second") == .allowed)
}

@Test(.timeLimit(.minutes(1))) func aBindingCountsThroughItsExpirySecondAndNotAfter() {
  let roster = GrantRoster(
    roles: [role("reader", read())],
    identities: [identity("alice", bindings: [RoleBinding(role: "reader", scope: nil, expires: now)])])
  #expect(roster.read("alice", at: now) == .allowed)
  #expect(roster.read("alice", at: now + 1) == .denied(.bindingExpired))
}

@Test(.timeLimit(.minutes(1))) func anExpiredWideBindingLeavesOnlyTheLiveNarrowOne() {
  let roster = GrantRoster(
    roles: [role("reader", read())],
    identities: [
      identity(
        "alice",
        bindings: [
          RoleBinding(role: "reader", scope: nil, expires: now - 1),
          RoleBinding(role: "reader", scope: GrantScope(jobClasses: ["build"]), expires: nil),
        ])
    ])
  #expect(roster.read("alice", jobClass: "build") == .allowed)
  #expect(roster.read("alice", jobClass: "deploy") == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func aBindingToARoleWithoutThePermissionGivesNothing() {
  let roster = GrantRoster(
    roles: [role("reader", read()), role("other", grant(.jobsCancel))],
    identities: [identity("alice", bindings: [RoleBinding(role: "other", scope: nil, expires: now - 1)])])
  #expect(roster.read("alice") == .denied(.permissionNotGranted))
}

// MARK: - Scope

@Test(.timeLimit(.minutes(1))) func aJobClassMustBeCoveredWhenTheGrantRestrictsIt() {
  let roster = GrantRoster(
    roles: [role("reader", read(GrantScope(jobClasses: ["build-*", "test"])))],
    identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("alice", jobClass: "build-ios") == .allowed)
  #expect(roster.read("alice", jobClass: "test") == .allowed)
  #expect(roster.read("alice", jobClass: "testing") == .denied(.outOfScope))
  #expect(roster.read("alice", jobClass: "build") == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func aRestrictedDimensionTheRequestDoesNotSupplyIsNotCovered() {
  let roster = GrantRoster(
    roles: [role("reader", read(GrantScope(jobClasses: ["build"])))],
    identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("alice", jobClass: nil) == .denied(.outOfScope))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    GrantScope(tiers: ["routine"]), GrantScope(repos: ["*"]), GrantScope(templates: ["*"]),
    GrantScope(endpoints: ["*"]),
  ])
func aDimensionTheRequestDoesNotSupplyNeverMatches(scope: GrantScope) {
  let roster = GrantRoster(
    roles: [role("reader", read(scope))], identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("alice") == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func ownRestrictsToTheSubjectsOwnObjects() {
  let roster = GrantRoster(
    roles: [role("reader", read(GrantScope(own: true)))], identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("alice", own: true) == .allowed)
  #expect(roster.read("alice", own: false) == .denied(.outOfScope))
  #expect(roster.read("alice", own: nil) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func nodeLabelsConfineWhereTheWorkLands() {
  let roster = GrantRoster(
    roles: [role("worker", grant(.nodeJobsRun, GrantScope(nodeLabels: ["linux-*"])))],
    identities: [identity("node-1", kind: .node, roles: ["worker"])])
  #expect(roster.run("node-1", labels: ["linux-arm", "gpu"]) == .allowed)
  #expect(roster.run("node-1", labels: ["macos", "gpu"]) == .denied(.outOfScope))
  #expect(roster.run("node-1", labels: []) == .denied(.outOfScope))
  #expect(roster.run("node-1", labels: nil) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func oneGrantMustCoverEveryDimension() {
  // Class from one grant and labels from another never combine.
  let roster = GrantRoster(
    roles: [
      RosterRole(
        name: "worker", builtin: false,
        grants: [
          grant(.nodeJobsRun, GrantScope(jobClasses: ["build"], nodeLabels: ["macos"])),
          grant(.nodeJobsRun, GrantScope(jobClasses: ["test"], nodeLabels: ["linux"])),
        ])
    ],
    identities: [identity("node-1", kind: .node, roles: ["worker"])])
  #expect(roster.run("node-1", jobClass: "build", labels: ["macos"]) == .allowed)
  #expect(roster.run("node-1", jobClass: "test", labels: ["linux"]) == .allowed)
  #expect(roster.run("node-1", jobClass: "build", labels: ["linux"]) == .denied(.outOfScope))
  #expect(roster.run("node-1", jobClass: "test", labels: ["macos"]) == .denied(.outOfScope))
}

// MARK: - Narrowing

@Test(.timeLimit(.minutes(1))) func aBindingNarrowsItsRoleAndNeverWidensIt() {
  let wide: [String] = ["*"]
  let roster = GrantRoster(
    roles: [role("reader", read(GrantScope(jobClasses: ["build-*"], own: true)))],
    identities: [
      identity(
        "star", bindings: [RoleBinding(role: "reader", scope: GrantScope(jobClasses: wide), expires: nil)]),
      identity(
        "outside",
        bindings: [
          RoleBinding(role: "reader", scope: GrantScope(jobClasses: ["deploy", "build-*"]), expires: nil)
        ]
      ),
      identity("unowned", bindings: [RoleBinding(role: "reader", scope: GrantScope(), expires: nil)]),
      identity(
        "narrow",
        bindings: [RoleBinding(role: "reader", scope: GrantScope(jobClasses: ["build-ios"]), expires: nil)]),
    ])
  #expect(roster.read("star", jobClass: "deploy", own: true) == .denied(.outOfScope))
  #expect(roster.read("star", jobClass: "build-ios", own: true) == .allowed)
  #expect(roster.read("outside", jobClass: "deploy", own: true) == .denied(.outOfScope))
  #expect(roster.read("unowned", jobClass: "build-ios", own: false) == .denied(.outOfScope))
  #expect(roster.read("narrow", jobClass: "build-ios", own: true) == .allowed)
  #expect(roster.read("narrow", jobClass: "build-mac", own: true) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func aBindingAddsRestrictionsTheGrantLeavesOpen() {
  let roster = GrantRoster(
    roles: [role("reader", read())],
    identities: [
      identity("alice", bindings: [RoleBinding(role: "reader", scope: GrantScope(own: true), expires: nil)])
    ])
  #expect(roster.read("alice", own: true) == .allowed)
  #expect(roster.read("alice", own: false) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func twoBindingsOfOneRoleEachCoverOnlyTheirOwnNarrowing() {
  let roster = GrantRoster(
    roles: [role("worker", grant(.nodeJobsRun, GrantScope(jobClasses: ["build", "test", "deploy"])))],
    identities: [
      identity(
        "node-1", kind: .node,
        bindings: [
          RoleBinding(
            role: "worker", scope: GrantScope(jobClasses: ["build"], nodeLabels: ["macos"]), expires: nil),
          RoleBinding(
            role: "worker", scope: GrantScope(jobClasses: ["test"], nodeLabels: ["linux"]), expires: nil),
        ])
    ])
  #expect(roster.run("node-1", jobClass: "build", labels: ["macos"]) == .allowed)
  #expect(roster.run("node-1", jobClass: "test", labels: ["linux"]) == .allowed)
  #expect(roster.run("node-1", jobClass: "build", labels: ["linux"]) == .denied(.outOfScope))
  #expect(roster.run("node-1", jobClass: "deploy", labels: ["macos"]) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func aNarrowingAppliesOnlyToTheDimensionsEachPermissionHas() {
  // One worker role, narrowed per node by job class: its heartbeat and result grants have no class to narrow.
  let roster = GrantRoster(
    roles: [
      RosterRole(
        name: "worker", builtin: true,
        grants: [grant(.nodeJobsRun), grant(.nodeHeartbeat), grant(.nodeResultsReport)])
    ],
    identities: [
      identity(
        "node-1", kind: .node,
        bindings: [RoleBinding(role: "worker", scope: GrantScope(jobClasses: ["build"]), expires: nil)])
    ])
  let evaluator = roster.evaluator
  #expect(evaluator.holds(.nodeHeartbeat, by: "node-1", evidence: .none, at: now) == .allowed)
  #expect(evaluator.holds(.nodeResultsReport, by: "node-1", evidence: .none, at: now) == .allowed)
  #expect(roster.run("node-1", jobClass: "build") == .allowed)
  #expect(roster.run("node-1", jobClass: "test") == .denied(.outOfScope))
}

/// The coordinator holds `node.route` and `roster.read` and nothing else: routing satisfies no other permission.
@Test(.timeLimit(.minutes(1))) func routingGrantsNothingButItself() {
  let roster = GrantRoster(
    roles: [RosterRole(name: "coordinator", builtin: true, grants: [grant(.nodeRoute), grant(.rosterRead)])],
    identities: [
      identity(
        "coordinator-1", kind: .node, bindings: [RoleBinding(role: "coordinator", scope: nil, expires: nil)])
    ])
  let evaluator = roster.evaluator
  for permission in Permission.catalog {
    let held = evaluator.holds(permission, by: "coordinator-1", evidence: .none, at: now) == .allowed
    #expect(held == [Permission.nodeRoute, .rosterRead].contains(permission), "\(permission.name)")
  }
  #expect(roster.run("coordinator-1") == .denied(.permissionNotGranted))
}

/// A gateway holds `node.model.serve`, `node.heartbeat` and `roster.read`: serving satisfies no other permission.
@Test(.timeLimit(.minutes(1))) func servingGrantsNothingButItself() {
  let held: [Permission] = [.nodeModelServe, .nodeHeartbeat, .rosterRead]
  let roster = GrantRoster(
    roles: [RosterRole(name: "model-gateway", builtin: true, grants: held.map { grant($0) })],
    identities: [
      identity(
        "gateway-1", kind: .node, bindings: [RoleBinding(role: "model-gateway", scope: nil, expires: nil)])
    ])
  for permission in Permission.catalog {
    let decision = roster.evaluator.holds(permission, by: "gateway-1", evidence: .none, at: now)
    #expect((decision == .allowed) == held.contains(permission), "\(permission.name)")
  }
}

/// A route matches an exact entry or a prefix, as bytes; a request that names no route is never covered by a grant
/// restricting routes.
@Test(.timeLimit(.minutes(1))) func aModelRouteMustBeCoveredWhenTheGrantRestrictsIt() {
  let roster = GrantRoster(
    roles: [role("invoker", grant(.modelInvoke, GrantScope(modelRoutes: ["fleet-*", "local"])))],
    identities: [identity("alice", roles: ["invoker"])])
  #expect(roster.invoke("alice", route: "fleet-large") == .allowed)
  #expect(roster.invoke("alice", route: "fleet-") == .allowed)
  #expect(roster.invoke("alice", route: "local") == .allowed)
  #expect(roster.invoke("alice", route: "local-large") == .denied(.outOfScope))
  #expect(roster.invoke("alice", route: "fleet") == .denied(.outOfScope))
  #expect(roster.invoke("alice", route: "Fleet-large") == .denied(.outOfScope))
  #expect(roster.invoke("alice", route: nil) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func aGrantWithoutRoutesCoversEveryRouteAndNone() {
  let roster = GrantRoster(
    roles: [role("invoker", grant(.modelInvoke))], identities: [identity("alice", roles: ["invoker"])])
  #expect(roster.invoke("alice", route: "anything") == .allowed)
  #expect(roster.invoke("alice", route: nil) == .allowed)
}

/// A binding narrows the routes of `model.invoke` and leaves the role's other permissions alone.
@Test(.timeLimit(.minutes(1))) func aBindingNarrowsTheRoutes() {
  let roster = GrantRoster(
    roles: [
      RosterRole(
        name: "chat", builtin: false,
        grants: [grant(.modelInvoke), grant(.modelUsageRead, GrantScope(own: true))])
    ],
    identities: [
      identity(
        "alice",
        bindings: [RoleBinding(role: "chat", scope: GrantScope(modelRoutes: ["local"]), expires: nil)])
    ])
  #expect(roster.invoke("alice", route: "local") == .allowed)
  #expect(roster.invoke("alice", route: "fleet") == .denied(.outOfScope))
  #expect(
    roster.evaluator.evaluate(
      .modelUsageRead, by: "alice", attributes: RequestAttributes(own: true), evidence: .none, at: now)
      == .allowed)
}

/// A grant of a permission the engine does not know loads and never matches, however close its name.
@Test(.timeLimit(.minutes(1))) func aGrantOfAnUnknownPermissionNeverMatches() {
  let roster = GrantRoster(
    roles: [
      RosterRole(
        name: "future", builtin: false,
        grants: ["model.invoke.batch", "model.*", "model.Invoke"].map {
          Grant(permission: $0, scope: GrantScope(), condition: .none)
        })
    ],
    identities: [identity("alice", roles: ["future"])])
  #expect(roster.invoke("alice", route: "local") == .denied(.permissionNotGranted))
}

// MARK: - Conditions

@Test(.timeLimit(.minutes(1))) func deviceNeedsAPresenceSignatureByAPresenceGatedKey() {
  let roster = GrantRoster(
    roles: [role("reader", read(condition: .device))],
    identities: [
      identity("hardware", roles: ["reader"]),
      identity("one-half", roles: ["reader"], presence: KeyProtection(mldsa: .software, ecdsa: .hardware)),
      identity("software", roles: ["reader"], presence: KeyProtection(mldsa: .software, ecdsa: .software)),
      identity("keyless", roles: ["reader"], presence: nil),
    ])
  let touched = AuthorizationEvidence(presence: true, rosterContentHash: Fixture.rosterContentHash)
  #expect(roster.read("hardware") == .denied(.presenceRequired))
  #expect(roster.read("hardware", evidence: touched) == .allowed)
  #expect(roster.read("one-half", evidence: touched) == .allowed)
  #expect(roster.read("software", evidence: touched) == .denied(.presenceKeyNotHardware))
  #expect(roster.read("keyless", evidence: touched) == .denied(.presenceRequired))
}

@Test(.timeLimit(.minutes(1))) func vaultAndConsoleConditionsAreNeverMetHere() {
  let roster = GrantRoster(
    roles: [role("vaulted", read(condition: .vault)), role("console-only", read(condition: .console))],
    identities: [
      identity("alice", roles: ["vaulted"]), identity("console-1", kind: .console, roles: ["console-only"]),
    ])
  let presence = AuthorizationEvidence(presence: true, rosterContentHash: Fixture.rosterContentHash)
  #expect(roster.read("alice", evidence: presence) == .denied(.vaultApprovalRequired))
  #expect(roster.read("console-1", evidence: presence) == .denied(.consoleRequired))
}

@Test(.timeLimit(.minutes(1))) func anyCoveringGrantWhoseConditionIsMetAllows() {
  let roster = GrantRoster(
    roles: [
      RosterRole(
        name: "reader", builtin: false,
        grants: [read(condition: .device), read(GrantScope(jobClasses: ["build"]))])
    ],
    identities: [identity("alice", roles: ["reader"])])
  #expect(roster.read("alice", jobClass: "build") == .allowed)
  #expect(roster.read("alice", jobClass: "test") == .denied(.presenceRequired))
}

@Test(.timeLimit(.minutes(1))) func theFirstCoveringGrantInRosterOrderNamesTheDenial() {
  let roster = GrantRoster(
    roles: [
      role("vaulted", read(condition: .vault)), role("touched", read(condition: .device)),
    ],
    identities: [
      identity("vault-first", roles: ["vaulted", "touched"]),
      identity("touch-first", roles: ["touched", "vaulted"]),
    ])
  #expect(roster.read("vault-first") == .denied(.vaultApprovalRequired))
  #expect(roster.read("touch-first") == .denied(.presenceRequired))
}

/// A presence signature recorded for later rosters names the SHA-256 digest of the presence key that made it, and
/// counts for `model.invoke` alone, and only while the roster evaluated holds that key for the signer, protected so it
/// proves a touch: another key, however protected, or none, is `presence_required`, and the same key made software
/// only `presence_key_not_hardware`. Any other permission takes nothing from it, the right key or not. Evidence with
/// no presence by the subject, or checked under another roster, records none; a credit read back from a row is the one
/// recorded.
@Test(.timeLimit(.minutes(1))) func aRecordedPresenceCountsOnlyForTheKeyThatMadeIt() throws {
  let invoker = RosterRole(
    name: "invoker", builtin: false,
    grants: [grant(.modelInvoke, condition: .device), read(condition: .device)])
  let roster = GrantRoster(
    roles: [invoker],
    identities: [
      identity("alice", roles: ["invoker"]), identity("keyless", roles: ["invoker"], presence: nil),
    ])
  let recorded = try #require(roster.evaluator.recording(touched, by: "alice"))
  #expect(recorded.keyDigest == Data(SHA256.hash(data: Data("presence-alice".utf8))))
  #expect(RecordedPresence.rehydrating(fromRow: recorded.keyDigest) == recorded)
  for wrong in [Data(), recorded.keyDigest.dropLast(), recorded.keyDigest + [0]] {
    #expect(RecordedPresence.rehydrating(fromRow: Data(wrong)) == nil)
  }
  let credit = AuthorizationEvidence(recorded: recorded)
  #expect(roster.invoke("alice", evidence: credit) == .allowed)
  #expect(roster.read("alice", evidence: credit) == .denied(.presenceRequired))
  #expect(roster.read("alice", evidence: touched) == .allowed)
  func rotated(to key: RosterPublicKey?) -> GrantRoster {
    var alice = identity("alice", roles: ["invoker"])
    alice.presenceKey = key
    return GrantRoster(roles: [invoker], identities: [alice])
  }
  let same = RosterPublicKey(publicKey: Data("presence-alice".utf8), protection: hardwareKeys)
  let other = RosterPublicKey(publicKey: Data("presence-alice-2".utf8), protection: hardwareKeys)
  let softwareOnly = RosterPublicKey(
    publicKey: same.publicKey, protection: KeyProtection(mldsa: .software, ecdsa: .software))
  #expect(rotated(to: same).invoke("alice", evidence: credit) == .allowed)
  #expect(rotated(to: same).read("alice", evidence: credit) == .denied(.presenceRequired))
  #expect(rotated(to: other).invoke("alice", evidence: credit) == .denied(.presenceRequired))
  #expect(rotated(to: other).invoke("alice", evidence: touched) == .allowed)
  #expect(rotated(to: nil).invoke("alice", evidence: credit) == .denied(.presenceRequired))
  #expect(rotated(to: softwareOnly).invoke("alice", evidence: credit) == .denied(.presenceKeyNotHardware))
  let stale = AuthorizationEvidence(presence: true, rosterContentHash: Data(repeating: 0x22, count: 32))
  for none in [
    roster.evaluator.recording(.none, by: "alice"), roster.evaluator.recording(stale, by: "alice"),
    roster.evaluator.recording(touched, by: "keyless"), roster.evaluator.recording(touched, by: "mallory"),
  ] {
    #expect(none == nil)
  }
  #expect(
    roster.invoke("alice", evidence: AuthorizationEvidence(recorded: nil)) == .denied(.presenceRequired))
}

// MARK: - Tiers

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["routine"], false, AuthorizationDecision.allowed), (["routine"], true, .allowed),
    (["guarded"], false, .denied(.presenceRequired)), (["guarded"], true, .allowed),
    (["restricted"], false, .denied(.templateRequired)), (["restricted"], true, .denied(.templateRequired)),
    (["release"], false, .denied(.templateRequired)), (["release"], true, .denied(.templateRequired)),
  ])
func eachTierCeremonySetsTheSubmitFloor(tiers: [String], presence: Bool, expected: AuthorizationDecision) {
  let roster = submitRoster()
  #expect(roster.submit("alice", tiers: Set(tiers), evidence: presence ? touched : .none) == expected)
}

@Test(.timeLimit(.minutes(1))) func aTouchTierNeedsAHardwarePresenceKey() {
  let roster = submitRoster()
  #expect(
    roster.submit("software", tiers: ["guarded"], evidence: touched) == .denied(.presenceKeyNotHardware))
  #expect(roster.submit("keyless", tiers: ["guarded"], evidence: touched) == .denied(.presenceRequired))
  #expect(roster.submit("software", tiers: ["routine"], evidence: touched) == .allowed)
}

@Test(.timeLimit(.minutes(1))) func theStrictestNamedTierApplies() {
  let roster = submitRoster()
  #expect(roster.submit("alice", tiers: ["routine", "guarded"]) == .denied(.presenceRequired))
  #expect(roster.submit("alice", tiers: ["routine", "guarded"], evidence: touched) == .allowed)
  #expect(
    roster.submit("alice", tiers: ["guarded", "release"], evidence: touched) == .denied(.templateRequired))
}

/// No touch can meet a template-only tier, so that is the reason the client must act on.
@Test(.timeLimit(.minutes(1))) func templateRequiredComesBeforePresence() {
  let roster = submitRoster()
  #expect(roster.submit("alice", tiers: ["guarded", "restricted"]) == .denied(.templateRequired))
  #expect(roster.submit("software", tiers: ["restricted"], evidence: touched) == .denied(.templateRequired))
}

@Test(.timeLimit(.minutes(1))) func namingNoTierNeedsNothing() {
  #expect(submitRoster().submit("alice", tiers: []) == .allowed)
}

/// The floor is evaluated before the subject: a tier missing from the roster is refused for anyone.
@Test(.timeLimit(.minutes(1))) func aTierMissingFromTheRosterIsRefused() {
  let roster = submitRoster()
  #expect(roster.submit("alice", tiers: ["routine", "secret"]) == .denied(.unknownTier))
  #expect(roster.submit("mallory", tiers: ["secret"]) == .denied(.unknownTier))
  #expect(roster.submit("mallory", tiers: ["routine"]) == .denied(.unknownSubject))
}

/// A verifier that cannot see the tiers, and a question asked without a request, cannot evaluate the floor.
@Test(.timeLimit(.minutes(1))) func aByTierFloorWithoutTiersIsNotSupported() {
  let roster = submitRoster()
  #expect(roster.submit("alice", tiers: nil, evidence: touched) == .denied(.conditionNotSupported))
  #expect(
    roster.evaluator.holds(.jobsSubmit, by: "alice", evidence: touched, at: now)
      == .denied(.conditionNotSupported))
}

@Test(.timeLimit(.minutes(1))) func theGrantsOwnConditionJoinsTheTierFloor() {
  let roster = submitRoster(grants: [grant(.jobsSubmit, condition: .device)])
  #expect(roster.submit("alice", tiers: ["routine"]) == .denied(.presenceRequired))
  #expect(roster.submit("alice", tiers: ["routine"], evidence: touched) == .allowed)
  #expect(roster.submit("alice", tiers: ["release"], evidence: touched) == .denied(.templateRequired))
}

@Test(.timeLimit(.minutes(1))) func aTierScopeCoversAJobWhenEveryNamedTierIsCovered() {
  let roster = submitRoster(grants: [grant(.jobsSubmit, GrantScope(tiers: ["routine", "gu*"]))])
  #expect(roster.submit("alice", tiers: ["routine"]) == .allowed)
  #expect(roster.submit("alice", tiers: ["routine", "guarded"], evidence: touched) == .allowed)
  #expect(roster.submit("alice", tiers: ["routine", "restricted"]) == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: ["relevant"]) == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: []) == .allowed)
}

/// `rel*` reads as a prefix of bytes, so it covers `release` and `relevant` alike; the ceremony still applies.
@Test(.timeLimit(.minutes(1))) func aTierPrefixIsOnlyAPrefix() {
  let roster = submitRoster(grants: [grant(.jobsSubmit, GrantScope(tiers: ["rel*"]))])
  #expect(roster.submit("alice", tiers: ["relevant"]) == .allowed)
  #expect(roster.submit("alice", tiers: ["release"], evidence: touched) == .denied(.templateRequired))
  #expect(roster.submit("alice", tiers: ["routine"]) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func aBindingNarrowsTiersAndRepos() {
  let roster = submitRoster(
    bindings: [
      RoleBinding(
        role: "submitter", scope: GrantScope(tiers: ["routine"], repos: ["github.com/acme/app"]), expires: nil
      )
    ])
  #expect(roster.submit("alice", tiers: ["routine"], repos: ["github.com/acme/app"]) == .allowed)
  #expect(roster.submit("alice", tiers: ["guarded"], evidence: touched) == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: [], repos: ["github.com/acme/other"]) == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: [], repos: []) == .allowed)
}

@Test(.timeLimit(.minutes(1))) func aRepoScopeCoversAJobWhenEveryNamedRepoIsCovered() {
  let roster = submitRoster(
    grants: [grant(.jobsSubmit, GrantScope(repos: ["github.com/acme/app", "github.com/tools/*"]))])
  #expect(roster.submit("alice", tiers: [], repos: ["github.com/acme/app"]) == .allowed)
  #expect(
    roster.submit("alice", tiers: [], repos: ["github.com/tools/lint", "github.com/acme/app"]) == .allowed)
  #expect(
    roster.submit("alice", tiers: [], repos: ["github.com/acme/app", "github.com/evil/x"])
      == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: [], repos: ["github.com/acme/application"]) == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: [], repos: ["GitHub.com/acme/app"]) == .denied(.outOfScope))
  #expect(roster.submit("alice", tiers: [], repos: []) == .allowed)
  #expect(roster.submit("alice", tiers: [], repos: nil) == .denied(.outOfScope))
}

/// Matching is bytewise: `github.com/acme*` would also cover another owner whose name starts the same, which is why
/// the roster refuses a repository prefix that does not end in `/` (RosterTests).
@Test(.timeLimit(.minutes(1))) func aRepoPrefixIsOnlyAPrefix() {
  let roster = submitRoster(grants: [grant(.jobsSubmit, GrantScope(repos: ["github.com/acme*"]))])
  #expect(roster.submit("alice", tiers: [], repos: ["github.com/acme-evil/x"]) == .allowed)
  #expect(roster.submit("alice", tiers: [], repos: ["github.com/other/x"]) == .denied(.outOfScope))
}

/// The decided rule for submit: a job that requests no labels is not covered by a label-restricted grant.
@Test(.timeLimit(.minutes(1))) func aSubmitNamingNoLabelsIsOutsideALabelRestriction() {
  let roster = submitRoster(grants: [grant(.jobsSubmit, GrantScope(nodeLabels: ["macos"]))])
  #expect(roster.submit("alice", tiers: [], labels: ["macos"]) == .allowed)
  #expect(roster.submit("alice", tiers: [], labels: []) == .denied(.outOfScope))
}

@Test(.timeLimit(.minutes(1))) func holdingIgnoresScopeButNotConditionsOrExpiry() {
  let roster = GrantRoster(
    roles: [
      role("worker", grant(.nodeJobsRun, GrantScope(jobClasses: ["build"]))),
      role("touched-worker", grant(.nodeJobsRun, condition: .device)),
    ],
    identities: [
      identity("node-1", kind: .node, roles: ["worker"]),
      identity("node-2", kind: .node, roles: ["touched-worker"]),
      identity(
        "node-3", kind: .node, bindings: [RoleBinding(role: "worker", scope: nil, expires: now - 1)]),
    ])
  let evaluator = roster.evaluator
  #expect(evaluator.holds(.nodeJobsRun, by: "node-1", evidence: .none, at: now) == .allowed)
  #expect(evaluator.holds(.nodeJobsRun, by: "node-2", evidence: .none, at: now) == .denied(.presenceRequired))
  #expect(evaluator.holds(.nodeJobsRun, by: "node-3", evidence: .none, at: now) == .denied(.bindingExpired))
}

// MARK: - Evidence

@Test(.timeLimit(.minutes(1))) func evidenceCreditsPresenceOnlyForTheSignersOwnPresenceSignature() throws {
  let identityKey = try SoftwareCompositeSigningKey()
  let presenceKey = try SoftwareCompositeSigningKey()
  let otherPresenceKey = try SoftwareCompositeSigningKey()
  let directory = TestDirectory(
    rosterVersion: 1,
    entries: [
      .rosterKey("alice"): DirectoryEntry(
        identityKey: identityKey.publicKey, presenceKey: presenceKey.publicKey, isActive: true, expiresAt: nil
      ),
      .rosterKey("bob"): DirectoryEntry(
        identityKey: nil, presenceKey: otherPresenceKey.publicKey, isActive: true, expiresAt: nil),
    ])
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: ManualClock(Fixture.now), replayStore: InMemoryReplayStore())
  let type = try ObjectType(Fixture.objectType)
  let touched = try SignedObject.sign(
    header: try Fixture.header(presenceSigner: .rosterKey("alice")), body: Fixture.body,
    signers: [.identity(.rosterKey("alice"), identityKey), .presence(.rosterKey("alice"), presenceKey)])
  let untouched = try SignedObject.sign(
    header: try Fixture.header(), body: Fixture.body, signers: [.identity(.rosterKey("alice"), identityKey)])
  // Only roster verification lets another identity's presence key sign; it must never count as the signer's.
  let touchedByBob = try SignedObject.sign(
    header: try Fixture.header(presenceSigner: .rosterKey("bob")), body: Fixture.body,
    signers: [.identity(.rosterKey("alice"), identityKey), .presence(.rosterKey("bob"), otherPresenceKey)])
  let withPresence = try verifier.check(
    touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  let withoutPresence = try verifier.check(
    untouched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  let withBobsPresence = try verifier.check(
    touchedByBob.encoded, expecting: type, signers: directory, highestEpochSeen: 1,
    presenceMayBeAnotherSigner: true)
  #expect(AuthorizationEvidence(withPresence).presence)
  #expect(!AuthorizationEvidence(withoutPresence).presence)
  #expect(!AuthorizationEvidence(withBobsPresence).presence)
  #expect(!AuthorizationEvidence.none.presence)
}

/// Evidence is honored only by an evaluator over the roster its signatures were checked against, identified by
/// content hash, so another roster of the same version does not count: under any other, even a grant with no
/// condition is refused. ``AuthorizationEvidence/none`` proves nothing, so it fits every roster.
@Test(.timeLimit(.minutes(1))) func evidenceFromAnotherRosterIsRefused() throws {
  let roster = GrantRoster(
    roles: [role("reader", read()), role("touch-reader", read(condition: .device))],
    identities: [identity("alice", roles: ["reader"]), identity("bob", roles: ["touch-reader"])])
  let otherHash = Data(repeating: 0x22, count: 32)
  let stale = AuthorizationEvidence(presence: true, rosterContentHash: otherHash)
  #expect(roster.read("alice", evidence: stale) == .denied(.evidenceRosterMismatch))
  #expect(roster.read("bob", evidence: stale) == .denied(.evidenceRosterMismatch))
  #expect(roster.read("mallory", evidence: stale) == .denied(.evidenceRosterMismatch))
  #expect(
    roster.evaluator.holds(.jobsStatusRead, by: "alice", evidence: stale, at: now)
      == .denied(.evidenceRosterMismatch))
  #expect(roster.read("alice", evidence: .none) == .allowed)
  let current = AuthorizationEvidence(presence: true, rosterContentHash: Fixture.rosterContentHash)
  #expect(roster.read("bob", evidence: current) == .allowed)

  let identityKey = try SoftwareCompositeSigningKey()
  // The same version as the evaluated roster, other content.
  let directory = TestDirectory(
    rosterVersion: 1, rosterContentHash: otherHash,
    entries: [
      .rosterKey("alice"): DirectoryEntry(
        identityKey: identityKey.publicKey, presenceKey: nil, isActive: true, expiresAt: nil)
    ])
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: ManualClock(Fixture.now), replayStore: InMemoryReplayStore())
  let object = try SignedObject.sign(
    header: try Fixture.header(), body: Fixture.body, signers: [.identity(.rosterKey("alice"), identityKey)])
  let checked = try verifier.check(
    object.encoded, expecting: try ObjectType(Fixture.objectType), signers: directory, highestEpochSeen: 1)
  #expect(AuthorizationEvidence(checked).rosterContentHash == otherHash)
  #expect(roster.read("alice", evidence: AuthorizationEvidence(checked)) == .denied(.evidenceRosterMismatch))
}

/// A repeat check is only for an object already recorded: on a fresh one it refuses, and records nothing.
@Test(.timeLimit(.minutes(1))) func aRepeatCheckRefusesAnObjectNeverRecorded() throws {
  let identityKey = try SoftwareCompositeSigningKey()
  let presenceKey = try SoftwareCompositeSigningKey()
  let directory = TestDirectory(
    rosterVersion: 1,
    entries: [
      .rosterKey("alice"): DirectoryEntry(
        identityKey: identityKey.publicKey, presenceKey: presenceKey.publicKey, isActive: true,
        expiresAt: nil)
    ])
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: ManualClock(Fixture.now), replayStore: InMemoryReplayStore())
  let type = try ObjectType(Fixture.objectType)
  let touched = try SignedObject.sign(
    header: try Fixture.header(presenceSigner: .rosterKey("alice")), body: Fixture.body,
    signers: [.identity(.rosterKey("alice"), identityKey), .presence(.rosterKey("alice"), presenceKey)])
  #expect(throws: SignedObjectRejection.notRecorded) {
    try verifier.checkRepeat(touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  }
  _ = try verifier.verify(touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  #expect(
    AuthorizationEvidence(
      try verifier.checkRepeat(touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
    ).presence)
}

/// A repeat of a recorded object is checked again in full, replay aside, and its evidence is what its own
/// signatures prove: the same as the first copy's, never more. A repeat whose presence signature does not
/// verify is refused.
@Test(.timeLimit(.minutes(1))) func aRepeatIsCheckedAgainAndKeepsItsPresence() throws {
  let identityKey = try SoftwareCompositeSigningKey()
  let presenceKey = try SoftwareCompositeSigningKey()
  let directory = TestDirectory(
    rosterVersion: 1,
    entries: [
      .rosterKey("alice"): DirectoryEntry(
        identityKey: identityKey.publicKey, presenceKey: presenceKey.publicKey, isActive: true,
        expiresAt: nil)
    ])
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: ManualClock(Fixture.now), replayStore: InMemoryReplayStore())
  let type = try ObjectType(Fixture.objectType)
  let header = try Fixture.header(presenceSigner: .rosterKey("alice"))
  let touched = try SignedObject.sign(
    header: header, body: Fixture.body,
    signers: [.identity(.rosterKey("alice"), identityKey), .presence(.rosterKey("alice"), presenceKey)])
  _ = try verifier.verify(touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  #expect(throws: SignedObjectRejection.replayed) {
    try verifier.check(touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  }
  let repeated = try verifier.checkRepeat(
    touched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  #expect(repeated.object.contentHash == touched.contentHash)
  #expect(AuthorizationEvidence(repeated).presence)
  #expect(AuthorizationEvidence(repeated).rosterContentHash == Fixture.rosterContentHash)

  let untouched = try SignedObject.sign(
    header: try Fixture.header(), body: Fixture.body, signers: [.identity(.rosterKey("alice"), identityKey)])
  _ = try verifier.verify(untouched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  #expect(
    !AuthorizationEvidence(
      try verifier.checkRepeat(untouched.encoded, expecting: type, signers: directory, highestEpochSeen: 1)
    ).presence)

  // The same object with one byte of its presence signature, the last slot, changed.
  var encoded = touched.encoded
  encoded[encoded.endIndex - 100] ^= 0x01
  let forged = try SignedObject(parsing: encoded)
  #expect(forged.signatures[0] == touched.signatures[0])
  #expect(forged.signatures[1] != touched.signatures[1])
  #expect(forged.contentHash == touched.contentHash)
  #expect(throws: SignedObjectRejection.invalidSignature) {
    try verifier.checkRepeat(encoded, expecting: type, signers: directory, highestEpochSeen: 1)
  }
}

// MARK: - Properties

/// SplitMix64, so a failing seed replays exactly.
struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

private let propertySeeds: [UInt64] = Array(1...8)

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func evaluationAgreesWithTheReferenceModel(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    for request in RandomRequest.all(&random, count: 10) {
      let decision = roster.evaluator.evaluate(
        request.permission, by: request.subject, attributes: request.attributes, evidence: request.evidence,
        at: request.time)
      #expect(
        decision == ReferenceModel.decide(roster.document, request),
        "seed \(seed): \(request) on \(roster.document.roles) \(roster.document.identities.map(\.bindings))")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func narrowingABindingNeverTurnsADenialIntoAnAllow(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    var narrowed = roster
    for index in narrowed.document.identities.indices {
      for binding in narrowed.document.identities[index].bindings.indices {
        let extra = RandomRoster.scope(&random)
        narrowed.document.identities[index].bindings[binding].scope = RandomRoster.conjoin(
          narrowed.document.identities[index].bindings[binding].scope, extra)
      }
    }
    for request in RandomRequest.all(&random, count: 10) where !roster.allows(request) {
      #expect(!narrowed.allows(request), "seed \(seed): narrowing allowed \(request)")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func addingAGrantNeverTurnsAnAllowIntoADenial(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    var wider = roster
    let index = Int.random(in: wider.document.roles.indices, using: &random)
    wider.document.roles[index].grants.append(RandomRoster.grant(&random))
    for request in RandomRequest.all(&random, count: 10) where roster.allows(request) {
      #expect(wider.allows(request), "seed \(seed): an added grant denied \(request)")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func allowOrDenyDoesNotDependOnRosterOrder(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    var shuffled = roster
    shuffled.document.roles.shuffle(using: &random)
    shuffled.document.tiers.shuffle(using: &random)
    for index in shuffled.document.roles.indices {
      shuffled.document.roles[index].grants.shuffle(using: &random)
    }
    for index in shuffled.document.identities.indices {
      shuffled.document.identities[index].bindings.shuffle(using: &random)
    }
    for request in RandomRequest.all(&random, count: 10) {
      #expect(roster.allows(request) == shuffled.allows(request), "seed \(seed): order changed \(request)")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func morePresenceNeverTurnsAnAllowIntoADenial(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    for var request in RandomRequest.all(&random, count: 10) where roster.allows(request) {
      request.evidence = AuthorizationEvidence(presence: true, rosterContentHash: Fixture.rosterContentHash)
      #expect(roster.allows(request), "seed \(seed): presence denied \(request)")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func namingAnotherTierOrRepoNeverTurnsADenialIntoAnAllow(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    for request in RandomRequest.all(&random, count: 10) where !roster.allows(request) {
      var moreTiers = request
      moreTiers.attributes.tiers?.insert(RandomRoster.requestedTier(&random))
      #expect(!roster.allows(moreTiers), "seed \(seed): another tier allowed \(moreTiers)")
      var moreRepos = request
      moreRepos.attributes.repos?.insert(
        RandomRoster.repos[Int.random(in: RandomRoster.repos.indices, using: &random)])
      #expect(!roster.allows(moreRepos), "seed \(seed): another repo allowed \(moreRepos)")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func aStricterCeremonyNeverTurnsADenialIntoAnAllow(seed: UInt64) {
  let levels: [CeremonyLevel] = [.auto, .touch, .template, .deploy]
  var random = SeededGenerator(state: seed)
  for _ in 0..<300 {
    let roster = RandomRoster.make(&random)
    var stricter = roster
    let index = Int.random(in: stricter.document.tiers.indices, using: &random)
    let level = levels.firstIndex(of: stricter.document.tiers[index].ceremony) ?? 0
    stricter.document.tiers[index].ceremony = levels[min(level + 1, levels.count - 1)]
    for request in RandomRequest.all(&random, count: 10) where !roster.allows(request) {
      #expect(!stricter.allows(request), "seed \(seed): a stricter ceremony allowed \(request)")
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: propertySeeds)
func theMatcherAgreesWithAByteOracle(seed: UInt64) {
  var random = SeededGenerator(state: seed)
  let alphabet = Array("ab-*")
  func word(_ length: Int) -> String {
    String((0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &random)] })
  }
  for _ in 0..<5_000 {
    let value = word(Int.random(in: 1...4, using: &random))
    var pattern = word(Int.random(in: 0...3, using: &random)).replacingOccurrences(of: "*", with: "a")
    if Bool.random(using: &random) { pattern += "*" }
    guard !pattern.isEmpty else { continue }
    let bytes = Array(value.utf8)
    let patternBytes = Array(pattern.utf8)
    let expected =
      patternBytes.last == 0x2A
      ? bytes.count >= patternBytes.count - 1
        && Array(bytes[0..<(patternBytes.count - 1)]) == patternBytes.dropLast()
      : bytes == patternBytes
    #expect(ScopePattern.matches(value, pattern: pattern) == expected, "\(value) against \(pattern)")
  }
}

@Test(.timeLimit(.minutes(1))) func theSameInputAlwaysGivesTheSameDecision() {
  var random = SeededGenerator(state: 42)
  let roster = RandomRoster.make(&random)
  let requests = RandomRequest.all(&random, count: 50)
  let first = requests.map(roster.decide)
  for _ in 0..<20 { #expect(requests.map(roster.decide) == first) }
}

// MARK: - Support

private let now: Int64 = 1_800_000_000

/// The public placeholder tiers, one per ceremony, plus `relevant` to show what a prefix covers.
let placeholderTiers = [
  RosterTier(name: "routine", ceremony: .auto), RosterTier(name: "guarded", ceremony: .touch),
  RosterTier(name: "restricted", ceremony: .template), RosterTier(name: "release", ceremony: .deploy),
  RosterTier(name: "relevant", ceremony: .auto),
]

private let touched = AuthorizationEvidence(presence: true, rosterContentHash: Fixture.rosterContentHash)

/// A `submitter` role holding `grants`, bound to `alice` (by `bindings` when given), to `software`, whose presence
/// key is held in software, and to `keyless`, which has none.
private func submitRoster(grants: [Grant] = [grant(.jobsSubmit)], bindings: [RoleBinding]? = nil)
  -> GrantRoster
{
  let submitter = [RoleBinding(role: "submitter", scope: nil, expires: nil)]
  return GrantRoster(
    tiers: placeholderTiers, roles: [RosterRole(name: "submitter", builtin: false, grants: grants)],
    identities: [
      identity("alice", bindings: bindings ?? submitter),
      identity("software", bindings: submitter, presence: KeyProtection(mldsa: .software, ecdsa: .software)),
      identity("keyless", bindings: submitter, presence: nil),
    ])
}

private let hardwareKeys = KeyProtection(mldsa: .hardware, ecdsa: .hardware)

private func grant(
  _ permission: Permission, _ scope: GrantScope = GrantScope(), condition: GrantCondition = .none
) -> Grant {
  Grant(permission: permission.name, scope: scope, condition: condition)
}

private func read(_ scope: GrantScope = GrantScope(), condition: GrantCondition = .none) -> Grant {
  grant(.jobsStatusRead, scope, condition: condition)
}

private func role(_ name: String, _ grant: Grant) -> RosterRole {
  RosterRole(name: name, builtin: false, grants: [grant])
}

private func identity(
  _ id: String, kind: IdentityKind = .operatorDevice, roles: [String] = [], bindings: [RoleBinding] = [],
  presence: KeyProtection? = hardwareKeys, labels: [String] = [], status: IdentityStatus = .active,
  expires: Int64? = nil
) -> RosterIdentity {
  RosterIdentity(
    id: id, kind: kind, owner: "operator",
    identityKey: RosterPublicKey(publicKey: Data(id.utf8), protection: hardwareKeys),
    presenceKey: presence.map { RosterPublicKey(publicKey: Data(("presence-" + id).utf8), protection: $0) },
    deviceClass: "mac", labels: labels,
    bindings: bindings + roles.map { RoleBinding(role: $0, scope: nil, expires: nil) }, status: status,
    expires: expires)
}

/// A roster document for evaluation alone.
struct GrantRoster {
  var document: RosterDocument

  init(tiers: [RosterTier] = [], roles: [RosterRole], identities: [RosterIdentity]) {
    document = RosterDocument(
      fleetID: Fixture.fleet, version: 1, previousHash: nil, epoch: 1,
      minimumEngineVersion: SemanticVersion.engine.description,
      minimumSuite: 1, tiers: tiers, roles: roles, identities: identities, vaultNodes: [], releaseKeys: [],
      recoveryKey: nil)
  }

  var evaluator: GrantEvaluator { GrantEvaluator(document: document, contentHash: Fixture.rosterContentHash) }

  func read(
    _ subject: String, jobClass: String? = "build", own: Bool? = true,
    evidence: AuthorizationEvidence = .none,
    at time: Int64 = now
  ) -> AuthorizationDecision {
    evaluator.evaluate(
      .jobsStatusRead, by: subject, attributes: RequestAttributes(jobClass: jobClass, own: own),
      evidence: evidence,
      at: time)
  }

  func invoke(_ subject: String, evidence: AuthorizationEvidence) -> AuthorizationDecision {
    evaluator.evaluate(
      .modelInvoke, by: subject, attributes: RequestAttributes(route: "claude-opus"), evidence: evidence,
      at: now)
  }

  func run(_ subject: String, jobClass: String = "build", labels: Set<String>? = ["macos"])
    -> AuthorizationDecision
  {
    evaluator.evaluate(
      .nodeJobsRun, by: subject, attributes: RequestAttributes(jobClass: jobClass, nodeLabels: labels),
      evidence: .none, at: now)
  }

  func submit(
    _ subject: String, tiers: Set<String>?, repos: Set<String>? = nil, labels: Set<String>? = ["macos"],
    evidence: AuthorizationEvidence = .none
  ) -> AuthorizationDecision {
    evaluator.evaluate(
      .jobsSubmit, by: subject,
      attributes: RequestAttributes(jobClass: "build", nodeLabels: labels, tiers: tiers, repos: repos),
      evidence: evidence, at: now)
  }

  func invoke(_ subject: String, route: String?) -> AuthorizationDecision {
    evaluator.evaluate(
      .modelInvoke, by: subject, attributes: RequestAttributes(route: route), evidence: .none, at: now)
  }

  func decide(_ request: RandomRequest) -> AuthorizationDecision {
    evaluator.evaluate(
      request.permission, by: request.subject, attributes: request.attributes, evidence: request.evidence,
      at: request.time)
  }

  func allows(_ request: RandomRequest) -> Bool { decide(request) == .allowed }
}

/// Small random rosters over a tiny vocabulary, so patterns, classes and labels collide often.
enum RandomRoster {
  static let classes = ["a", "ab", "b", "ba"]
  static let patterns = ["a", "ab", "b", "a*", "b*", "*"]
  static let labels = ["x", "xy", "y"]
  static let labelPatterns = ["x", "xy", "y", "x*", "*"]
  static let subjects = ["s1", "s2", "s3"]
  static let tiers = ["t", "ta", "u"]
  static let tierPatterns = ["t", "t*", "u", "*"]
  static let repos = ["h/o/a", "h/o/ab", "h/p/a"]
  static let repoPatterns = ["h/o/a", "h/o/*", "h/p/a", "*"]
  static let routes = ["m", "mn", "n"]
  static let routePatterns = ["m", "m*", "n", "*"]
  static let permissions: [Permission] = [
    .jobsSubmit, .jobsStatusRead, .jobsCancel, .nodeJobsRun, .nodeHeartbeat, .modelInvoke,
  ]

  /// A tier a request may name: usually one of the roster's, sometimes one it lacks.
  static func requestedTier(_ random: inout SeededGenerator) -> String {
    let names = tiers + ["zz"]
    return names[Int.random(in: names.indices, using: &random)]
  }

  static func make(_ random: inout SeededGenerator) -> GrantRoster {
    let ceremonies: [CeremonyLevel] = [.auto, .auto, .touch, .template, .deploy]
    let rosterTiers = tiers.map { name in
      RosterTier(name: name, ceremony: ceremonies[Int.random(in: ceremonies.indices, using: &random)])
    }
    let roles = (0..<Int.random(in: 1...3, using: &random)).map { index in
      RosterRole(
        name: "r\(index)", builtin: false,
        grants: (0..<Int.random(in: 0...3, using: &random)).map { _ in grant(&random) })
    }
    let identities = subjects.map { id in
      identity(
        id, kind: Bool.random(using: &random) ? .node : .operatorDevice,
        bindings: (0..<Int.random(in: 0...3, using: &random)).map { _ in
          RoleBinding(
            role: roles[Int.random(in: roles.indices, using: &random)].name,
            scope: Bool.random(using: &random) ? scope(&random) : nil,
            expires: Bool.random(using: &random) ? nil : now + Int64.random(in: -2...2, using: &random))
        },
        presence: [nil, hardwareKeys, KeyProtection(mldsa: .software, ecdsa: .software)][
          Int.random(in: 0...2, using: &random)],
        status: Int.random(in: 0...9, using: &random) == 0 ? .suspended : .active,
        expires: Int.random(in: 0...9, using: &random) == 0 ? now - 1 : nil)
    }
    return GrantRoster(tiers: rosterTiers, roles: roles, identities: identities)
  }

  static func grant(_ random: inout SeededGenerator) -> Grant {
    let conditions: [GrantCondition] = [.none, .none, .device, .vault, .console]
    return Grant(
      permission: permissions[Int.random(in: permissions.indices, using: &random)].name,
      scope: scope(&random),
      condition: conditions[Int.random(in: conditions.indices, using: &random)])
  }

  static func scope(_ random: inout SeededGenerator) -> GrantScope {
    func some(_ values: [String]) -> [String]? {
      guard Bool.random(using: &random) else { return nil }
      return (0..<Int.random(in: 1...2, using: &random)).map { _ in
        values[Int.random(in: values.indices, using: &random)]
      }
    }
    return GrantScope(
      jobClasses: some(patterns), tiers: some(tierPatterns), nodeLabels: some(labelPatterns),
      repos: some(repoPatterns), modelRoutes: some(routePatterns),
      own: Bool.random(using: &random) ? true : nil)
  }

  /// A scope at least as narrow as both: each list the other restricts is replaced by one value it allows.
  static func conjoin(_ first: GrantScope?, _ second: GrantScope) -> GrantScope {
    guard var result = first else { return second }
    if result.jobClasses == nil { result.jobClasses = second.jobClasses }
    if result.nodeLabels == nil { result.nodeLabels = second.nodeLabels }
    if result.tiers == nil { result.tiers = second.tiers }
    if result.repos == nil { result.repos = second.repos }
    if result.modelRoutes == nil { result.modelRoutes = second.modelRoutes }
    if second.own == true { result.own = true }
    return result
  }
}

struct RandomRequest: CustomStringConvertible {
  var permission: Permission
  var subject: String
  var attributes: RequestAttributes
  var evidence: AuthorizationEvidence
  var time: Int64

  static func all(_ random: inout SeededGenerator, count: Int) -> [RandomRequest] {
    (0..<count).map { _ in
      let labels = RandomRoster.labels.filter { _ in Bool.random(using: &random) }
      let tiers = (0..<Int.random(in: 0...2, using: &random)).map { _ in RandomRoster.requestedTier(&random) }
      let repos = RandomRoster.repos.filter { _ in Bool.random(using: &random) }
      return RandomRequest(
        permission: RandomRoster.permissions[
          Int.random(in: RandomRoster.permissions.indices, using: &random)],
        subject: (RandomRoster.subjects + ["nobody"])[Int.random(in: 0...3, using: &random)],
        attributes: RequestAttributes(
          jobClass: Bool.random(using: &random)
            ? RandomRoster.classes[Int.random(in: RandomRoster.classes.indices, using: &random)] : nil,
          nodeLabels: Bool.random(using: &random) ? Set(labels) : nil,
          own: [nil, true, false][Int.random(in: 0...2, using: &random)],
          tiers: Int.random(in: 0...3, using: &random) == 0 ? nil : Set(tiers),
          repos: Bool.random(using: &random) ? Set(repos) : nil,
          route: Bool.random(using: &random)
            ? RandomRoster.routes[Int.random(in: RandomRoster.routes.indices, using: &random)] : nil),
        evidence: AuthorizationEvidence(
          presence: Bool.random(using: &random), rosterContentHash: Fixture.rosterContentHash),
        time: now + Int64.random(in: -1...2, using: &random))
    }
  }

  var description: String {
    "\(permission.name) by \(subject) \(attributes) presence \(evidence.presence) at \(time)"
  }
}

/// The rules of docs/spec/grants.md written out a second time, as plainly as possible, to check the evaluator
/// against.
enum ReferenceModel {
  static func decide(_ document: RosterDocument, _ request: RandomRequest) -> AuthorizationDecision {
    let permission = request.permission
    // The catalog: jobs.submit by tier (auto none, touch device, higher only through a template); every other
    // permission has a fixed floor.
    var floor: [GrantCondition] = []
    var templateOnly = false
    if permission == .jobsSubmit {
      guard let tiers = request.attributes.tiers else { return .denied(.conditionNotSupported) }
      for name in tiers {
        var ceremony: CeremonyLevel?
        for tier in document.tiers where tier.name == name { ceremony = tier.ceremony }
        switch ceremony {
        case nil: return .denied(.unknownTier)
        case .auto: break
        case .touch: floor.append(.device)
        case .template, .deploy: templateOnly = true
        }
      }
    } else if case .condition(let fixed) = permission.floor {
      floor = [fixed]
    }
    var found: RosterIdentity?
    for candidate in document.identities where candidate.id == request.subject {
      found = candidate
      break
    }
    guard let subject = found else { return .denied(.unknownSubject) }
    if subject.status != .active { return .denied(.subjectNotActive) }
    if let expires = subject.expires, request.time > expires { return .denied(.subjectNotActive) }

    var anyGrant = false
    var live: [(Grant, GrantScope?)] = []
    for binding in subject.bindings {
      var role: RosterRole?
      for candidate in document.roles where candidate.name == binding.role {
        role = candidate
        break
      }
      guard let role else { continue }
      for grant in role.grants where grant.permission == permission.name {
        anyGrant = true
        let expired = binding.expires.map { request.time > $0 } ?? false
        if !expired { live.append((grant, binding.scope)) }
      }
    }
    if !anyGrant { return .denied(.permissionNotGranted) }
    if live.isEmpty { return .denied(.bindingExpired) }

    var covering: [Grant] = []
    for (grant, narrowing) in live {
      var covered = inScope(grant.scope, request.attributes, dimensions: Set(ScopeDimension.allCases))
      if let narrowing {
        covered = covered && inScope(narrowing, request.attributes, dimensions: permission.scopes)
      }
      if covered { covering.append(grant) }
    }
    if covering.isEmpty { return .denied(.outOfScope) }

    var firstReason: AuthorizationDenial?
    for grant in covering {
      let conditions = floor + [grant.condition]
      var reason: AuthorizationDenial?
      if templateOnly {
        reason = .templateRequired
      } else if conditions.contains(.device) {
        if !request.evidence.presence || subject.presenceKey == nil {
          reason = .presenceRequired
        } else if let protection = subject.presenceKey?.protection, protection.mldsa == .software,
          protection.ecdsa == .software
        {
          reason = .presenceKeyNotHardware
        }
      }
      if reason == nil, conditions.contains(.vault) { reason = .vaultApprovalRequired }
      if reason == nil, conditions.contains(.console) { reason = .consoleRequired }
      guard let reason else { return .allowed }
      if firstReason == nil { firstReason = reason }
    }
    return .denied(firstReason ?? .outOfScope)
  }

  private static func inScope(
    _ scope: GrantScope, _ attributes: RequestAttributes, dimensions: Set<ScopeDimension>
  ) -> Bool {
    func matches(_ value: String, _ entries: [String]) -> Bool {
      entries.contains { entry in
        entry.hasSuffix("*") ? value.hasPrefix(String(entry.dropLast())) : value == entry
      }
    }
    if dimensions.contains(.jobClasses), let classes = scope.jobClasses {
      guard let jobClass = attributes.jobClass, matches(jobClass, classes) else { return false }
    }
    if dimensions.contains(.modelRoutes), let routes = scope.modelRoutes {
      guard let route = attributes.route, matches(route, routes) else { return false }
    }
    if dimensions.contains(.nodeLabels), let labels = scope.nodeLabels {
      guard let requested = attributes.nodeLabels, requested.contains(where: { matches($0, labels) }) else {
        return false
      }
    }
    for (dimension, list, named) in [
      (ScopeDimension.tiers, scope.tiers, attributes.tiers), (.repos, scope.repos, attributes.repos),
    ] where dimensions.contains(dimension) {
      guard let list else { continue }
      guard let named else { return false }
      for value in named where !matches(value, list) { return false }
    }
    for (dimension, list) in [(ScopeDimension.templates, scope.templates), (.endpoints, scope.endpoints)]
    where dimensions.contains(dimension) && list != nil {
      return false
    }
    if dimensions.contains(.own), scope.own != nil, attributes.own != true { return false }
    return true
  }
}
