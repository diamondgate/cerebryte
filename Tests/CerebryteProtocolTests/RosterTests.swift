import CerebryteProtocol
import Foundation
import Testing

// MARK: - Development mode

@Test(.timeLimit(.minutes(1))) func developmentModeAcceptsADevelopmentSignedGenesisVisibly() throws {
  let fleet = try RosterFixture()
  let genesis = try fleet.genesis()
  let roster = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  #expect(roster.acceptedUnderDevelopmentKey)
  #expect(roster.document == genesis)
}

@Test(.timeLimit(.minutes(1))) func productionModeRefusesADevelopmentSignedRoster() throws {
  let fleet = try RosterFixture()
  let genesis = try fleet.signedByDevelopmentKey(fleet.genesis())
  #expect(throws: RosterRejection.object(.developmentSignerNotAccepted)) {
    try fleet.productionVerifier().verify(genesis, current: nil, highestEpochSeen: 0)
  }
  let current = try fleet.productionGenesis()
  let update = try fleet.signedByDevelopmentKey(fleet.update(of: current), rosterVersion: 1)
  #expect(throws: RosterRejection.object(.developmentSignerNotAccepted)) {
    try fleet.productionVerifier().verify(update, current: current, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func developmentModeRequiresTheDevelopmentKeyAlone() throws {
  let fleet = try RosterFixture()
  let current = try fleet.developmentGenesis()
  let productionSigned = try fleet.signedByVaultAndConsole(fleet.update(of: current), rosterVersion: 1)
  let withPresence = try fleet.sign(
    fleet.update(of: current), rosterVersion: 1,
    signers: [
      .identity(.developmentKey, fleet.developmentKey),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ])
  for update in [productionSigned, withPresence] {
    #expect(throws: RosterRejection.signersNotAuthorized) {
      try fleet.developmentVerifier().verify(update, current: current, highestEpochSeen: 1)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func developmentSignedRosterUnderAnotherDevelopmentKeyIsInvalid() throws {
  let fleet = try RosterFixture()
  let other = try SoftwareCompositeSigningKey()
  #expect(throws: RosterRejection.object(.invalidSignature)) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(fleet.genesis(), key: other), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func rostersNeverChainAcrossTrustModes() throws {
  let fleet = try RosterFixture()
  let developmentRoster = try fleet.developmentGenesis()
  let update = try fleet.signedByVaultAndConsole(fleet.update(of: developmentRoster), rosterVersion: 1)
  #expect(throws: RosterRejection.trustModeMismatch) {
    try fleet.productionVerifier().verify(update, current: developmentRoster, highestEpochSeen: 1)
  }
  let productionRoster = try fleet.productionGenesis()
  let developmentUpdate = try fleet.signedByDevelopmentKey(
    fleet.update(of: productionRoster), rosterVersion: 1)
  #expect(throws: RosterRejection.trustModeMismatch) {
    try fleet.developmentVerifier().verify(developmentUpdate, current: productionRoster, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func verifiedRosterNeverResolvesTheDevelopmentKey() throws {
  let fleet = try RosterFixture()
  let roster = try fleet.developmentGenesis()
  #expect(roster.entry(for: .developmentKey) == nil)
  #expect(roster.entry(for: .sessionCertificate(Data(repeating: 1, count: 32))) == nil)
  #expect(roster.entry(for: .rosterKey("vault-1")) != nil)
  let devSigned = try SignedObject.sign(
    header: try Fixture.header(signer: .developmentKey), body: Fixture.body,
    signers: [.identity(.developmentKey, fleet.developmentKey)])
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: fleet.clock, replayStore: InMemoryReplayStore())
  #expect(throws: SignedObjectRejection.developmentSignerNotAccepted) {
    try verifier.verify(
      devSigned.encoded, expecting: try ObjectType(Fixture.objectType), signers: roster, highestEpochSeen: 1)
  }
}

// MARK: - Production signers, declared by the current roster

@Test(.timeLimit(.minutes(1))) func productionGenesisIsAcceptedAgainstItsEnrollmentAnchor() throws {
  let fleet = try RosterFixture()
  let roster = try fleet.productionGenesis()
  #expect(!roster.acceptedUnderDevelopmentKey)
  #expect(roster.document.version == 1)
}

@Test(.timeLimit(.minutes(1))) func productionGenesisNeedsAnAnchor() throws {
  let fleet = try RosterFixture()
  #expect(throws: RosterRejection.genesisNotAnchored) {
    try fleet.productionVerifier(anchored: false).verify(
      try fleet.signedByVaultAndConsole(fleet.genesis(), rosterVersion: 0), current: nil, highestEpochSeen: 0)
  }
}

/// Refused before any signature is checked: anyone could have sent it.
@Test(.timeLimit(.minutes(1))) func aRefusalBeforeTheSignersAreKnownDoesNotFollowSignatures() throws {
  let fleet = try RosterFixture()
  let genesis = try fleet.signedByVaultAndConsole(fleet.genesis(), rosterVersion: 0)
  let unanchored = try fleet.productionVerifier(anchored: false)
  #expect(!unanchored.refusalFollowsSignatures(.genesisNotAnchored, of: genesis, after: nil))
  #expect(!unanchored.refusalFollowsSignatures(.trustModeMismatch, of: genesis, after: nil))
  #expect(unanchored.refusalFollowsSignatures(.invalidGenesis, of: genesis, after: nil))
}

@Test(.timeLimit(.minutes(1))) func productionGenesisMustListTheAnchoredKeysAndVaultNode() throws {
  let fleet = try RosterFixture()
  var otherKey = try fleet.genesis()
  otherKey.identities[0].identityKey.publicKey = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  var notAVaultNode = try fleet.genesis()
  notAVaultNode.vaultNodes = ["worker-1"]
  for genesis in [otherKey, notAVaultNode] {
    #expect(throws: RosterRejection.anchorMismatch) {
      try fleet.productionVerifier().verify(
        try fleet.signedByVaultAndConsole(genesis, rosterVersion: 0), current: nil, highestEpochSeen: 0)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func productionGenesisAnchorsMustBeActive() throws {
  let fleet = try RosterFixture()
  for index in [0, 1] {
    var genesis = try fleet.genesis()
    genesis.identities[index].status = .suspended
    #expect(throws: RosterRejection.anchorNotActive) {
      try fleet.productionVerifier().verify(
        try fleet.signedByVaultAndConsole(genesis, rosterVersion: 0), current: nil, highestEpochSeen: 0)
    }
  }
}

// MARK: - Liveness: every roster can be replaced

@Test(.timeLimit(.minutes(1))) func rosterLeavingNoActiveVaultNodeIsRefused() throws {
  let fleet = try RosterFixture()
  let current = try fleet.productionGenesis()
  var suspended = try fleet.update(of: current)
  suspended.identities[0].status = .suspended
  var expired = try fleet.update(of: current)
  expired.identities[0].expires = Fixture.now - 1
  var unlisted = try fleet.update(of: current)
  unlisted.vaultNodes = []
  for next in [suspended, expired, unlisted] {
    #expect(throws: RosterRejection.noActiveVaultNode) {
      try fleet.productionVerifier().verify(
        try fleet.signedByVaultAndConsole(next, rosterVersion: 1), current: current, highestEpochSeen: 1)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func rosterLeavingNoActiveConsoleWithAPresenceKeyIsRefused() throws {
  let fleet = try RosterFixture()
  let current = try fleet.productionGenesis()
  var suspended = try fleet.update(of: current)
  suspended.identities[1].status = .revoked
  var expired = try fleet.update(of: current)
  expired.identities[1].expires = Fixture.now - 1
  var withoutPresence = try fleet.update(of: current)
  withoutPresence.identities[1].presenceKey = nil
  for next in [suspended, expired, withoutPresence] {
    #expect(throws: RosterRejection.noActiveConsole) {
      try fleet.productionVerifier().verify(
        try fleet.signedByVaultAndConsole(next, rosterVersion: 1), current: current, highestEpochSeen: 1)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func livenessAppliesToDevelopmentRostersToo() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.vaultNodes = []
  #expect(throws: RosterRejection.noActiveVaultNode) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func productionUpdateSignedByVaultNodeAndConsolePresenceIsAccepted() throws {
  let fleet = try RosterFixture()
  let current = try fleet.productionGenesis()
  let next = try fleet.productionVerifier().verify(
    try fleet.signedByVaultAndConsole(fleet.update(of: current), rosterVersion: 1), current: current,
    highestEpochSeen: 1)
  #expect(next.document.version == 2)
  #expect(next.document.previousHash == current.contentHash)
  #expect(!next.acceptedUnderDevelopmentKey)
}

@Test(.timeLimit(.minutes(1))) func productionUpdateWithoutConsolePresenceIsRefused() throws {
  let fleet = try RosterFixture()
  let current = try fleet.productionGenesis()
  let vaultOnly = try fleet.sign(
    fleet.update(of: current), rosterVersion: 1, signers: [.identity(.rosterKey("vault-1"), fleet.vaultNode)])
  #expect(throws: RosterRejection.signersNotAuthorized) {
    try fleet.productionVerifier().verify(vaultOnly, current: current, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func productionUpdateSignedByANodeTheCurrentRosterDoesNotNameIsRefused() throws
{
  let fleet = try RosterFixture()
  let current = try fleet.productionGenesis()
  let workerSigned = try fleet.sign(
    fleet.update(of: current), rosterVersion: 1,
    signers: [
      .identity(.rosterKey("worker-1"), fleet.worker),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ])
  #expect(throws: RosterRejection.signersNotAuthorized) {
    try fleet.productionVerifier().verify(workerSigned, current: current, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func productionUpdateWithAPresenceSignatureFromANonConsoleIdentityIsRefused()
  throws
{
  let fleet = try RosterFixture()
  let current = try fleet.productionGenesis()
  let operatorPresence = try fleet.sign(
    fleet.update(of: current), rosterVersion: 1,
    signers: [
      .identity(.rosterKey("vault-1"), fleet.vaultNode),
      .presence(.rosterKey("laptop"), fleet.operatorPresence),
    ])
  #expect(throws: RosterRejection.signersNotAuthorized) {
    try fleet.productionVerifier().verify(operatorPresence, current: current, highestEpochSeen: 1)
  }
}

// The roster that is current decides who signs the next one, not verifier configuration.
@Test(.timeLimit(.minutes(1))) func vaultSignersFollowTheCurrentRoster() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.productionVerifier()
  let first = try fleet.productionGenesis()
  var handover = try fleet.update(of: first)
  handover.vaultNodes = ["worker-1"]
  let second = try verifier.verify(
    try fleet.signedByVaultAndConsole(handover, rosterVersion: 1), current: first, highestEpochSeen: 1)
  let byOldVault = try fleet.signedByVaultAndConsole(fleet.update(of: second), rosterVersion: 2)
  #expect(throws: RosterRejection.signersNotAuthorized) {
    try verifier.verify(byOldVault, current: second, highestEpochSeen: 1)
  }
  let byNewVault = try fleet.sign(
    fleet.update(of: second), rosterVersion: 2,
    signers: [
      .identity(.rosterKey("worker-1"), fleet.worker),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ])
  _ = try verifier.verify(byNewVault, current: second, highestEpochSeen: 1)
}

// MARK: - Nothing is recorded against replay until every roster check passes

@Test(.timeLimit(.minutes(1))) func strippedConsoleSignatureDoesNotBurnTheGenuineRoster() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.productionVerifier()
  let current = try fleet.productionGenesis()
  let genuine = try fleet.signedByVaultAndConsole(fleet.update(of: current), rosterVersion: 1)
  let parsed = try SignedObject(parsing: genuine)
  let stripped = reframe(parsed, signatures: [parsed.signatures[0]])
  #expect(throws: RosterRejection.object(.signerListMismatch)) {
    try verifier.verify(stripped, current: current, highestEpochSeen: 1)
  }
  _ = try verifier.verify(genuine, current: current, highestEpochSeen: 1)
}

@Test(.timeLimit(.minutes(1))) func rosterRefusedAfterTheObjectChecksRecordsNothing() throws {
  let fleet = try RosterFixture()
  let store = InMemoryReplayStore()
  let encoded = try fleet.encode(fleet.genesis())
  var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
  json["deny"] = true
  let unknownField = try fleet.signedByDevelopmentKey(body: try JSONSerialization.data(withJSONObject: json))
  #expect(throws: RosterRejection.unknownField) {
    try fleet.developmentVerifier(replayStore: store).verify(unknownField, current: nil, highestEpochSeen: 0)
  }
  #expect(store.count == 0)

  // The same bytes, refused by one engine's configuration, are accepted by another sharing the store.
  let genesis = try fleet.signedByDevelopmentKey(fleet.genesis())
  #expect(throws: RosterRejection.consoleOnlyPermissionBoundRemotely) {
    try fleet.developmentVerifier(replayStore: store, consoleOnly: ["jobs.lease"]).verify(
      genesis, current: nil, highestEpochSeen: 0)
  }
  #expect(store.count == 0)
  _ = try fleet.developmentVerifier(replayStore: store).verify(genesis, current: nil, highestEpochSeen: 0)
  #expect(store.count == 1)
}

// MARK: - Chain

@Test(.timeLimit(.minutes(1))) func versionRollbackIsRefused() throws {
  let fleet = try RosterFixture()
  let current = try fleet.developmentGenesis()
  for version: UInt64 in [0, 1] {
    var update = try fleet.update(of: current)
    update.version = version
    #expect(throws: RosterRejection.versionNotIncreasing) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(update, rosterVersion: 1), current: current, highestEpochSeen: 1)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func brokenChainIsRefused() throws {
  let fleet = try RosterFixture()
  let current = try fleet.developmentGenesis()
  for previous in [nil, Data(repeating: 0, count: 32), current.contentHash.dropLast()] as [Data?] {
    var update = try fleet.update(of: current)
    update.previousHash = previous
    #expect(throws: RosterRejection.chainBroken) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(update, rosterVersion: 1), current: current, highestEpochSeen: 1)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func chainSkipsNoRosterBecauseEachHashCoversItsPredecessor() throws {
  let fleet = try RosterFixture()
  let first = try fleet.developmentGenesis()
  let verifier = try fleet.developmentVerifier()
  let second = try verifier.verify(
    try fleet.signedByDevelopmentKey(fleet.update(of: first), rosterVersion: 1), current: first,
    highestEpochSeen: 1)
  let third = try fleet.update(of: second)
  #expect(throws: RosterRejection.chainBroken) {
    try verifier.verify(
      try fleet.signedByDevelopmentKey(third, rosterVersion: 1), current: first, highestEpochSeen: 1)
  }
  _ = try verifier.verify(
    try fleet.signedByDevelopmentKey(third, rosterVersion: 2), current: second, highestEpochSeen: 1)
}

@Test(.timeLimit(.minutes(1))) func headerRosterVersionMustNameTheRosterBeingReplaced() throws {
  let fleet = try RosterFixture()
  let store = InMemoryReplayStore()
  let current = try fleet.developmentGenesis()
  #expect(throws: RosterRejection.notBasedOnCurrentRoster) {
    try fleet.developmentVerifier(replayStore: store).verify(
      try fleet.signedByDevelopmentKey(fleet.update(of: current), rosterVersion: 0), current: current,
      highestEpochSeen: 1)
  }
  #expect(store.count == 0)
  #expect(throws: RosterRejection.object(.rosterStale)) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(fleet.update(of: current), rosterVersion: 2), current: current,
      highestEpochSeen: 1)
  }
  #expect(throws: RosterRejection.object(.rosterStale)) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(fleet.genesis(), rosterVersion: 1), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func rosterEpochNeverGoesBackwards() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.epoch = 3
  let current = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  var update = try fleet.update(of: current)
  update.epoch = 2
  // Even a caller that passes too low a highest-seen epoch cannot accept an older-epoch roster.
  #expect(throws: RosterRejection.epochRegressed) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(update, rosterVersion: 1), current: current, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func genesisMustBeVersionOneWithoutAPreviousHash() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.version = 2
  #expect(throws: RosterRejection.invalidGenesis) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
  genesis = try fleet.genesis()
  genesis.previousHash = Data(repeating: 1, count: 32)
  #expect(throws: RosterRejection.invalidGenesis) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func bodyMustAgreeWithTheSignedHeader() throws {
  let fleet = try RosterFixture()
  var otherFleet = try fleet.genesis()
  otherFleet.fleetID = Fixture.otherFleet
  var otherEpoch = try fleet.genesis()
  otherEpoch.epoch = 2
  for document in [otherFleet, otherEpoch] {
    #expect(throws: RosterRejection.headerMismatch) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(document, epoch: 1), current: nil, highestEpochSeen: 0)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func replayedRosterObjectIsRefused() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier()
  let genesis = try fleet.signedByDevelopmentKey(fleet.genesis())
  _ = try verifier.verify(genesis, current: nil, highestEpochSeen: 0)
  #expect(throws: RosterRejection.object(.replayed)) {
    try verifier.verify(genesis, current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func minimumSuiteMustBeAKnownSuite() throws {
  let fleet = try RosterFixture()
  for suite: UInt16 in [0, 2] {
    var genesis = try fleet.genesis()
    genesis.minimumSuite = suite
    #expect(throws: RosterRejection.unsupportedMinimumSuite) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
    }
  }
}

// MARK: - Console-only permissions

@Test(.timeLimit(.minutes(1))) func consoleOnlyPermissionBoundToANonConsoleIdentityIsRefused() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(
    RosterRole(
      name: "roster-editor", builtin: false,
      grants: [Grant(permission: "roster.change", scope: GrantScope(), condition: .console)]))
  genesis.identities[2].bindings.append(RoleBinding(role: "roster-editor", scope: nil, expires: nil))
  #expect(throws: RosterRejection.consoleOnlyPermissionBoundRemotely) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func consoleOnlyPermissionBoundToTheConsoleIdentityIsAccepted() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(
    RosterRole(
      name: "roster-editor", builtin: false,
      grants: [Grant(permission: "roster.change", scope: GrantScope(), condition: .console)]))
  genesis.identities[1].bindings.append(RoleBinding(role: "roster-editor", scope: nil, expires: nil))
  _ = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
}

// MARK: - Structure

@Test(.timeLimit(.minutes(1)), arguments: StructuralCase.allCases)
func structurallyInvalidRostersAreRefused(_ structuralCase: StructuralCase) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  structuralCase.apply(to: &genesis)
  #expect(throws: structuralCase.expected) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

enum StructuralCase: CaseIterable, Sendable {
  case duplicateIdentity, duplicateRole, duplicateTier, invalidIdentityID, unknownRole, unknownTier
  case invalidPattern, wildcardPermission, emptyScopeList, customBuiltinRole, duplicateKey
  case presenceEqualsIdentityKey, malformedKey, malformedReleaseKey, vaultNodeUnknown, vaultNodeNotANode
  case duplicateVaultNode, identityExpiryBeyondIJSON, bindingExpiryBeyondIJSON, negativeExpiry
  case wildcardTierName, wildcardRoleName, wildcardLabel, ownFalseInGrant, ownFalseInBinding
  case scopeNotInCatalog, nodeOnlyPermissionOnOperator, nodeOnlyPermissionOnConsole
  case capsOnOperator, capsWithTwoGPUs, capsWithThreeVMSlots, capBeyondIJSON, negativeCap
  case nodeWithoutCaps, capsWithoutCPU, capsWithoutMemory, bindingNarrowsADimensionItsRoleLacks
  case nodeGrantWithDeviceCondition, nodeGrantWithVaultCondition
  case boundMinAboveMax, backoffMinAboveMax, backoffStepsAboveEngineLimit, lostNeverAfterSuspect
  case boundBeyondIJSON, negativeBound

  var expected: RosterRejection {
    switch self {
    case .duplicateIdentity, .duplicateRole, .duplicateTier, .duplicateVaultNode: .duplicateName
    case .invalidIdentityID, .wildcardPermission, .wildcardTierName, .wildcardRoleName, .wildcardLabel:
      .invalidName
    case .ownFalseInGrant, .ownFalseInBinding: .invalidScope
    case .scopeNotInCatalog, .bindingNarrowsADimensionItsRoleLacks: .scopeNotAllowed
    case .nodeWithoutCaps, .capsWithoutCPU, .capsWithoutMemory: .missingCapacityCaps
    case .nodeGrantWithDeviceCondition, .nodeGrantWithVaultCondition: .conditionNotAllowed
    case .nodeOnlyPermissionOnOperator, .nodeOnlyPermissionOnConsole: .nodeOnlyPermissionBoundToNonNode
    case .capsOnOperator, .capsWithTwoGPUs, .capsWithThreeVMSlots: .invalidCapacityCaps
    case .boundMinAboveMax, .backoffMinAboveMax, .backoffStepsAboveEngineLimit, .lostNeverAfterSuspect:
      .invalidSchedulingBounds
    case .capBeyondIJSON, .negativeCap, .boundBeyondIJSON, .negativeBound: .integerOutOfRange
    case .unknownRole: .unknownRole
    case .unknownTier: .unknownTier
    case .invalidPattern: .invalidPattern
    case .emptyScopeList: .emptyScopeList
    case .customBuiltinRole: .invalidBuiltinRole
    case .duplicateKey, .presenceEqualsIdentityKey: .duplicateKey
    case .malformedKey, .malformedReleaseKey: .malformedKey
    case .vaultNodeUnknown, .vaultNodeNotANode: .invalidVaultNode
    case .identityExpiryBeyondIJSON, .bindingExpiryBeyondIJSON, .negativeExpiry: .integerOutOfRange
    }
  }

  func apply(to roster: inout RosterDocument) {
    switch self {
    case .duplicateIdentity: roster.identities[2].id = roster.identities[0].id
    case .duplicateRole: roster.roles.append(roster.roles[0])
    case .duplicateTier: roster.tiers.append(roster.tiers[0])
    case .invalidIdentityID: roster.identities[2].id = "two words"
    case .unknownRole: roster.identities[2].bindings[0].role = "missing"
    case .unknownTier: roster.roles[0].grants[0].scope.tiers = ["unlisted"]
    case .invalidPattern: roster.roles[0].grants[0].scope.repos = ["diamondgate/*/x*"]
    case .wildcardPermission: roster.roles[0].grants[0].permission = "jobs.*"
    case .emptyScopeList: roster.roles[0].grants[0].scope.nodeLabels = []
    case .customBuiltinRole: roster.roles[0].name = "custom-admin"
    case .duplicateKey:
      roster.identities[2].identityKey.publicKey = roster.identities[0].identityKey.publicKey
    case .presenceEqualsIdentityKey:
      let identityKey = roster.identities[1].identityKey.publicKey
      roster.identities[1].presenceKey?.publicKey = identityKey
    case .malformedKey: roster.identities[2].identityKey.publicKey = Data(repeating: 4, count: 2017)
    case .malformedReleaseKey: roster.releaseKeys[0].publicKey = Data(count: 10)
    case .vaultNodeUnknown: roster.vaultNodes.append("vault-9")
    case .vaultNodeNotANode: roster.vaultNodes.append("console-1")
    case .duplicateVaultNode: roster.vaultNodes.append("vault-1")
    case .identityExpiryBeyondIJSON: roster.identities[2].expires = 1 << 53
    case .bindingExpiryBeyondIJSON: roster.identities[2].bindings[0].expires = 1 << 53
    case .negativeExpiry: roster.identities[2].expires = -1
    case .wildcardTierName: roster.tiers[1].name = "sensitive*"
    case .wildcardRoleName: roster.roles[1].name = "work*"
    case .wildcardLabel: roster.identities[2].labels = ["gpu*"]
    case .ownFalseInGrant: roster.roles[1].grants[0].scope.own = false
    case .ownFalseInBinding: roster.identities[3].bindings[0].scope = GrantScope(own: false)
    case .scopeNotInCatalog: roster.roles[0].grants[0].scope.endpoints = ["/v1/jobs"]
    case .nodeOnlyPermissionOnOperator, .nodeOnlyPermissionOnConsole:
      roster.roles.append(
        RosterRole(
          name: "runner", builtin: false,
          grants: [Grant(permission: "node.heartbeat", scope: GrantScope(), condition: .none)]))
      let index = self == .nodeOnlyPermissionOnOperator ? 3 : 1
      roster.identities[index].bindings.append(RoleBinding(role: "runner", scope: nil, expires: nil))
    case .capsOnOperator: roster.identities[3].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: 1)
    case .capsWithTwoGPUs:
      roster.identities[2].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: 1, gpus: 2)
    case .capsWithThreeVMSlots:
      roster.identities[2].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: 1, macosVMSlots: 3)
    case .capBeyondIJSON: roster.identities[2].capacityCaps = CapacityCaps(memoryBytes: 1 << 53, cpuMillis: 1)
    case .nodeWithoutCaps: roster.identities[2].capacityCaps = nil
    case .capsWithoutCPU: roster.identities[2].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: nil)
    case .capsWithoutMemory: roster.identities[2].capacityCaps = CapacityCaps(memoryBytes: nil, cpuMillis: 1)
    case .nodeGrantWithDeviceCondition, .nodeGrantWithVaultCondition:
      roster.roles.append(
        RosterRole(
          name: "runner", builtin: false,
          grants: [
            Grant(
              permission: "node.jobs.run", scope: GrantScope(),
              condition: self == .nodeGrantWithDeviceCondition ? .device : .vault)
          ]))
    case .bindingNarrowsADimensionItsRoleLacks:
      roster.identities[3].bindings[0].scope = GrantScope(endpoints: ["/v1/jobs"])
    case .negativeCap: roster.identities[2].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: -1)
    case .boundMinAboveMax:
      roster.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4))
    case .backoffMinAboveMax:
      roster.scheduling = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 60, max: 30, maxSteps: 2))
    case .backoffStepsAboveEngineLimit:
      roster.scheduling = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 10, max: 60, maxSteps: 11))
    case .lostNeverAfterSuspect:
      roster.scheduling = SchedulingBounds(
        nodeSuspectAfterSeconds: TuningBound(min: 300, max: 600),
        nodeLostAfterSeconds: TuningBound(min: 120, max: 300))
    case .boundBeyondIJSON:
      roster.scheduling = SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 1 << 53))
    case .negativeBound:
      roster.scheduling = SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 10, max: 60, maxSteps: -1))
    }
  }
}

@Test(.timeLimit(.minutes(1))) func capacityCapsAtTheirLimitsAreAccepted() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].capacityCaps = CapacityCaps(
    memoryBytes: (1 << 53) - 1, cpuMillis: (1 << 53) - 1, gpus: 1, macosVMSlots: 2)
  genesis.identities[0].capacityCaps = CapacityCaps(memoryBytes: 0, cpuMillis: 0)
  let verified = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  #expect(verified.document.identities[2].capacityCaps == genesis.identities[2].capacityCaps)
}

/// `min == max` pins a setting; the liveness pair is refused only when no valid pair exists.
@Test(.timeLimit(.minutes(1))) func schedulingBoundsAtTheirLimitsAreAccepted() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.scheduling = SchedulingBounds(
    offerTimeoutSeconds: TuningBound(min: 60, max: 60),
    nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300),
    nodeLostAfterSeconds: TuningBound(min: 120, max: 30),
    queuedLimit: TuningBound(min: 0, max: (1 << 53) - 1),
    retryBackoffSeconds: BackoffBound(min: 0, max: 0, maxSteps: 10))
  #expect(throws: RosterRejection.invalidSchedulingBounds) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
  genesis.scheduling?.nodeLostAfterSeconds = TuningBound(min: 31, max: 31)
  let verified = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  #expect(verified.document.scheduling == genesis.scheduling)
}

/// The bounds have fixed keys, so a misspelled setting is refused rather than ignored.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#""scheduling":{"offer_timeout":{"min":1,"max":2}}"#, RosterRejection.unknownField),
    (#""scheduling":{"queued_limit":{"min":1,"max":2,"max_steps":1}}"#, .unknownField),
    (#""scheduling":{"retry_backoff_seconds":{"min":1,"max":2}}"#, .malformedBody),
    (#""scheduling":{"queued_limit":{"min":1}}"#, .malformedBody),
    (#""scheduling":{"queued_limit":null}"#, .unknownField),
  ])
func malformedSchedulingBoundsAreRefused(scheduling: String, expected: RosterRejection) throws {
  let fleet = try RosterFixture()
  let encoded = String(decoding: try fleet.encode(fleet.genesis()), as: UTF8.self)
  let body = Data(("{" + scheduling + "," + encoded.dropFirst()).utf8)
  #expect(throws: expected) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
  }
}

// MARK: - Relay

private let relayID = "0123456789abcdef0123456789abcdef"
private let relayRecord = RosterRelay(id: relayID, origins: ["https://relay.example.com"])

private func verifyGenesis(_ genesis: RosterDocument, _ fleet: RosterFixture) throws -> VerifiedRoster {
  try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
}

/// The minimum engine version against the version the verifier is given (docs/spec/roster.md, "Engine version").
@Test(.timeLimit(.minutes(1))) func aRosterForANewerEngineIsRefusedNamingBothVersions() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.minimumEngineVersion = "999.0.0"
  let refusal = RosterRejection.engineTooOld(minimum: "999.0.0", engine: SemanticVersion.engine.description)
  #expect(throws: refusal) { try verifyGenesis(genesis, fleet) }
  #expect(refusal.reason == "engine_too_old")
  #expect(
    refusal.detail
      == "the roster needs engine 999.0.0 or later; this engine is \(SemanticVersion.engine.description)")
}

/// The engine version is the running engine's unless the caller gives one.
@Test(.timeLimit(.minutes(1))) func theRunningEngineMeetsItsOwnVersionAsAMinimum() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.minimumEngineVersion = SemanticVersion.engine.description
  #expect(
    try verifyGenesis(genesis, fleet).document.minimumEngineVersion == SemanticVersion.engine.description)
}

@Test(.timeLimit(.minutes(1))) func aMinimumThatIsNotASemanticVersionOfATokensLengthIsRefused() throws {
  let fleet = try RosterFixture()
  let longest = "0.0.0+" + String(repeating: "a", count: 249)
  for (minimum, accepted) in [(longest, true), (longest + "a", false), ("0.1", false)] {
    var genesis = try fleet.genesis()
    genesis.minimumEngineVersion = minimum
    if accepted {
      #expect(try verifyGenesis(genesis, fleet).document.minimumEngineVersion == minimum)
    } else {
      #expect(throws: RosterRejection.invalidEngineVersion) { try verifyGenesis(genesis, fleet) }
    }
  }
}

/// A node re-verifying its stored chain after going back to an older engine refuses it.
@Test(.timeLimit(.minutes(1))) func aStoredRosterForANewerEngineIsRefusedAgain() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.minimumEngineVersion = "2.0.0"
  let encoded = try fleet.signedByDevelopmentKey(genesis)
  let newer = try fleet.developmentVerifier(engineVersion: "2.0.0")
  #expect(try newer.reverify(encoded, current: nil).document.minimumEngineVersion == "2.0.0")
  let older = try fleet.developmentVerifier(engineVersion: "1.0.0")
  #expect(throws: RosterRejection.engineTooOld(minimum: "2.0.0", engine: "1.0.0")) {
    try older.reverify(encoded, current: nil)
  }
}

/// The minimum is read before the body is decoded into the model, so it outranks what a newer roster brings
/// with it. A minimum that is no string is left to that decoding, as any missing or mistyped member is.
/// `minimum` is the member's value as JSON, or nil for no member.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      #""999.0.0""#,
      RosterRejection.engineTooOld(minimum: "999.0.0", engine: SemanticVersion.engine.description)
    ),
    (#""0.1""#, .invalidEngineVersion), (#""0.0.0""#, .unknownField), ("7", .malformedBody),
    ("null", .malformedBody), (nil, .malformedBody),
  ] as [(String?, RosterRejection)])
func theMinimumEngineVersionIsCheckedBeforeTheBodyIsDecoded(
  minimum: String?, refusal: RosterRejection
) throws {
  let fleet = try RosterFixture()
  let encoded = try fleet.encode(fleet.genesis())
  var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
  json["future_rule"] = true
  json["minimum_engine_version"] = try minimum.map {
    try JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed)
  }
  let roster = try fleet.signedByDevelopmentKey(body: try JSONSerialization.data(withJSONObject: json))
  #expect(throws: refusal) {
    try fleet.developmentVerifier().verify(roster, current: nil, highestEpochSeen: 0)
  }
}

/// Only a roster whose signatures and signers pass can make an engine name its version.
@Test(.timeLimit(.minutes(1))) func anUnauthenticatedRosterIsNotRefusedForItsMinimum() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.minimumEngineVersion = "999.0.0"
  let forged = try fleet.signedByDevelopmentKey(genesis, key: try SoftwareCompositeSigningKey())
  #expect(throws: RosterRejection.object(.invalidSignature)) {
    try fleet.developmentVerifier().verify(forged, current: nil, highestEpochSeen: 0)
  }
  let current = try fleet.productionGenesis()
  var next = try fleet.update(of: current)
  next.minimumEngineVersion = "999.0.0"
  let unauthorized = try fleet.sign(
    next, rosterVersion: 1, signers: [.identity(.rosterKey("vault-1"), fleet.vaultNode)])
  #expect(throws: RosterRejection.signersNotAuthorized) {
    try fleet.productionVerifier().verify(unauthorized, current: current, highestEpochSeen: 1)
  }
}

private let relayOriginCases: [([String], Bool)] = [
  (["https://relay.example.com"], true), (["https://a-b.example.com", "https://1relay.example.com"], true),
  (["https://relay.example.a1", "https://xn--bcher-kva.xn--p1ai"], true),
  (["https://relay.example.com", "https://relay.example.com:8443"], true),
  (
    [
      "https://relay.example.com:9", "https://relay.example.com:442", "https://relay.example.com:444",
      "https://relay.example.com:65534",
    ], true
  ),
  ([], false),
  (
    [
      "https://a.example.com", "https://b.example.com", "https://c.example.com", "https://d.example.com",
      "https://e.example.com",
    ], false
  ),
  (["https://relay.example.com", "https://relay.example.com"], false),
  (["http://relay.example.com"], false), (["HTTPS://relay.example.com"], false),
  (["https:/relay.example.com"], false), (["https://"], false), (["https://:8443"], false),
  (["https://Relay.example.com"], false), (["https://relay.example.COM"], false),
  (["https://relay.example.com/"], false), (["https://relay.example.com/path"], false),
  (["https://relay.example.com?x"], false), (["https://relay.example.com#x"], false),
  (["https://user@relay.example.com"], false), (["https://relay_1.example.com"], false),
  (["https://-relay.example.com"], false), (["https://relay-.example.com"], false),
  (["https://relay.example.-com"], false), (["https://relay..example.com"], false),
  (["https://.relay.example.com"], false), ([" https://relay.example.com"], false),
  (["https://relay.example.com "], false), (["https://relay.example.com\u{0}"], false),
  (["https://relay.e\u{301}xample.com"], false), (["https://relay.example.com:"], false),
  (["https://relay.example.com:+80"], false), (["https://relay.example.com: 80"], false),
  (["https://relay.example.com:0443"], false), (["https://relay.example.com:123456"], false),
  (["https://relay.example.com:8443:1"], false), (["https://relay.example.com:8443/"], false),
]

/// The origin grammar beyond the vectors (docs/spec/roster.md, "Relay"): each list is refused as a whole.
@Test(
  .timeLimit(.minutes(1)),
  arguments: relayOriginCases
)
func relayOriginsFollowTheGrammar(origins: [String], accepted: Bool) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.relay = RosterRelay(id: relayID, origins: origins)
  if accepted {
    #expect(try verifyGenesis(genesis, fleet).document.relay == genesis.relay)
  } else {
    #expect(throws: RosterRejection.invalidRelay, "\(origins)") { try verifyGenesis(genesis, fleet) }
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (relayID, true), ("ffffffffffffffffffffffffffffffff", true), (String(relayID.dropLast()), false),
    (relayID + "0", false), ("0123456789ABCDEF0123456789abcdef", false),
    ("g123456789abcdef0123456789abcdef", false),
    ("", false), ("0123456789abcdef-0123456789abcde", false),
  ])
func relayIDsAre32LowercaseHexDigits(id: String, accepted: Bool) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.relay = RosterRelay(id: id, origins: ["https://relay.example.com"])
  if accepted {
    _ = try verifyGenesis(genesis, fleet)
  } else {
    #expect(throws: RosterRejection.invalidRelay, "\(id)") { try verifyGenesis(genesis, fleet) }
  }
}

/// `development_key`, `development-key` and `other` are ids with a meaning of their own (issue #197), and none of them
/// is 32 hex digits, so none can be a relay's id.
@Test(.timeLimit(.minutes(1)), arguments: ["development_key", "development-key", "other"])
func noReservedIDCanBeARelayID(id: String) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.relay = RosterRelay(id: id, origins: ["https://relay.example.com"])
  #expect(throws: RosterRejection.invalidRelay) { try verifyGenesis(genesis, fleet) }
}

/// `development_key`, `development-key` and `other` already mean something else, so no identity has them (issue #197).
@Test(.timeLimit(.minutes(1)), arguments: ["development_key", "development-key", "other"])
func aReservedIdentityIDIsRefused(id: String) throws {
  #expect(RosterIdentity.reservedIDs.contains(id))
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].id = id
  #expect(throws: RosterRejection.reservedName) { try verifyGenesis(genesis, fleet) }
  genesis.identities[2].id = id.uppercased()
  _ = try verifyGenesis(genesis, fleet)
}

/// No identity id has `:`, which `<kind>:<id>` audiences such as `relay:<id>` keep for themselves.
@Test(.timeLimit(.minutes(1)), arguments: ["relay:\(relayID)", "worker:1", ":", "worker-1:"])
func anIdentityIDWithAColonIsRefused(id: String) throws {
  #expect(!RosterIdentity.isValidID(id))
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].id = id
  #expect(throws: RosterRejection.invalidName) { try verifyGenesis(genesis, fleet) }
}

/// Only identity ids are narrowed: a reserved name or a `:` keeps its grammar everywhere else.
@Test(.timeLimit(.minutes(1))) func reservedNamesAndColonsStayValidOutsideIdentityIDs() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.tiers.append(RosterTier(name: "other", ceremony: .auto))
  genesis.roles[1].name = "development_key"
  genesis.identities[2].bindings = [RoleBinding(role: "development_key", scope: nil, expires: nil)]
  genesis.identities[2].owner = "development-key"
  genesis.identities[2].deviceClass = "mac:studio"
  genesis.identities[2].labels = ["other", "zone:a"]
  genesis.releaseKeys[0].id = "release:1"
  _ = try verifyGenesis(genesis, fleet)
}

/// The identity ids' grammar and repeats are checked before the reserved ids: a reserved id given twice is a repeat.
/// No reserved id has a `:`, so none is refused for its grammar.
@Test(.timeLimit(.minutes(1))) func aRepeatedReservedIDIsADuplicateName() throws {
  #expect(RosterIdentity.reservedIDs.allSatisfy(RosterIdentity.isValidID))
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].id = "other"
  genesis.identities[3].id = "other"
  #expect(throws: RosterRejection.duplicateName) { try verifyGenesis(genesis, fleet) }
}

/// An id names either the relay or an identity, the coordinator's included, never both.
@Test(.timeLimit(.minutes(1))) func aRelayIDThatIsAnIdentitysIDIsRefused() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(coordinatorRole())
  genesis.identities[2].id = relayID
  genesis.identities[2].bindings = [RoleBinding(role: "coordinator", scope: nil, expires: nil)]
  genesis.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
  #expect(throws: RosterRejection.invalidRelay) { try verifyGenesis(genesis, fleet) }
  genesis.relay?.id = "f" + relayID.dropFirst()
  _ = try verifyGenesis(genesis, fleet)
}

/// Nor an id an earlier roster of the chain gave an identity, once the identity is gone: when a roster arrives, and
/// when a stored chain is verified again.
@Test(.timeLimit(.minutes(1))) func aRelayIDThatAnEarlierRosterGaveAnIdentityIsRefused() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier()
  var genesis = try fleet.genesis()
  genesis.identities[2].id = relayID
  let firstObject = try fleet.signedByDevelopmentKey(genesis)
  let first = try verifier.verify(firstObject, current: nil, highestEpochSeen: 0)
  var removed = first.document
  removed.version = 2
  removed.previousHash = first.contentHash
  removed.identities.remove(at: 2)
  let secondObject = try fleet.signedByDevelopmentKey(removed, rosterVersion: 1)
  let second = try verifier.verify(secondObject, current: first, highestEpochSeen: 1)
  var relayed = second.document
  relayed.version = 3
  relayed.previousHash = second.contentHash
  relayed.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
  let third = try fleet.signedByDevelopmentKey(relayed, rosterVersion: 2)
  #expect(throws: RosterRejection.invalidRelay) {
    try verifier.verify(third, current: second, highestEpochSeen: 1)
  }
  let reloaded = try verifier.reverify(
    secondObject, current: try verifier.reverify(firstObject, current: nil))
  #expect(throws: RosterRejection.invalidRelay) { try verifier.reverify(third, current: reloaded) }
  relayed.relay?.id = "f" + relayID.dropFirst()
  _ = try verifier.verify(
    try fleet.signedByDevelopmentKey(relayed, rosterVersion: 2), current: second, highestEpochSeen: 1)
}

/// The other way round: no identity takes an id an earlier roster of the chain gave the relay, once the relay is
/// gone, when a roster arrives and when a stored chain is verified again.
@Test(.timeLimit(.minutes(1))) func anIdentityIDThatAnEarlierRosterGaveTheRelayIsRefused() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier()
  var genesis = try fleet.genesis()
  genesis.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
  let firstObject = try fleet.signedByDevelopmentKey(genesis)
  let first = try verifier.verify(firstObject, current: nil, highestEpochSeen: 0)
  var removed = first.document
  removed.version = 2
  removed.previousHash = first.contentHash
  removed.relay = nil
  let secondObject = try fleet.signedByDevelopmentKey(removed, rosterVersion: 1)
  let second = try verifier.verify(secondObject, current: first, highestEpochSeen: 1)
  var taken = second.document
  taken.version = 3
  taken.previousHash = second.contentHash
  taken.identities[2].id = relayID
  let third = try fleet.signedByDevelopmentKey(taken, rosterVersion: 2)
  #expect(throws: RosterRejection.invalidRelay) {
    try verifier.verify(third, current: second, highestEpochSeen: 1)
  }
  let reloaded = try verifier.reverify(
    secondObject, current: try verifier.reverify(firstObject, current: nil))
  #expect(throws: RosterRejection.invalidRelay) { try verifier.reverify(third, current: reloaded) }
  taken.identities[2].id = "f" + relayID.dropFirst()
  _ = try verifier.verify(
    try fleet.signedByDevelopmentKey(taken, rosterVersion: 2), current: second, highestEpochSeen: 1)
}

/// Swift strings compare by canonical equivalence, so two spellings of one name are equal as strings; origins
/// are compared as bytes.
@Test(.timeLimit(.minutes(1))) func relayOriginsAreDistinctByTheirBytes() {
  let composed = "https://\u{E9}.example"
  let decomposed = "https://e\u{301}.example"
  #expect(composed == decomposed)
  #expect(RelayGrammar.areDistinct([composed, decomposed]))
  #expect(!RelayGrammar.areDistinct([composed, "https://\u{E9}.example"]))
  #expect(RelayGrammar.areDistinct([]))
}

/// The record has fixed members, and is absent rather than `null`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#""relay":null"#, RosterRejection.unknownField),
    (
      #""relay":{"id":"0123456789abcdef0123456789abcdef","origins":["https://relay.example.com"],"port":1}"#,
      .unknownField
    ),
    (
      #""relay":{"id":"0123456789abcdef0123456789abcdef","origins":["https://relay.example.com"],"x":null}"#,
      .unknownField
    ),
    (#""relay":{"id":"0123456789abcdef0123456789abcdef"}"#, .malformedBody),
    (#""relay":{"origins":["https://relay.example.com"]}"#, .malformedBody),
    (#""relay":{"id":"0123456789abcdef0123456789abcdef","origins":null}"#, .malformedBody),
    (#""relay":{"id":"0123456789abcdef0123456789abcdef","origins":[null]}"#, .malformedBody),
    (
      #""relay":{"id":"0123456789abcdef0123456789abcdef","origins":"https://relay.example.com"}"#,
      .malformedBody
    ),
    (#""relay":{"id":1,"origins":["https://relay.example.com"]}"#, .malformedBody),
    (#""relay":["https://relay.example.com"]"#, .malformedBody),
    (#""relay":"https://relay.example.com""#, .malformedBody),
  ])
func malformedRelayRecordsAreRefused(relay: String, expected: RosterRejection) throws {
  let fleet = try RosterFixture()
  let encoded = String(decoding: try fleet.encode(fleet.genesis()), as: UTF8.self)
  let body = Data(("{" + relay + "," + encoded.dropFirst()).utf8)
  #expect(throws: expected) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
  }
}

/// The record is checked after the scheduling bounds and the keys, and before liveness.
@Test(.timeLimit(.minutes(1))) func theRelayRecordIsCheckedAfterTheSchedulingBoundsAndBeforeLiveness() throws
{
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com:443"])
  var badBounds = genesis
  badBounds.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4))
  var badReleaseKey = genesis
  badReleaseKey.releaseKeys[0].publicKey = Data(count: 10)
  var noConsole = genesis
  noConsole.identities[1].status = .suspended
  var noVaultNode = genesis
  noVaultNode.vaultNodes = []
  for (document, expected) in [
    (badBounds, RosterRejection.invalidSchedulingBounds), (badReleaseKey, .malformedKey),
    (noConsole, .invalidRelay), (noVaultNode, .invalidRelay),
  ] {
    #expect(throws: expected) { try verifyGenesis(document, fleet) }
  }
}

/// The record round-trips, and a roster without one has no `relay` member, so every roster made before it is
/// encoded as it was.
@Test(.timeLimit(.minutes(1))) func theRelayRecordRoundTripsAndIsOmittedWhenAbsent() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  let without = try #require(try JSONSerialization.jsonObject(with: fleet.encode(genesis)) as? [String: Any])
  #expect(without["relay"] == nil)
  genesis.relay = RosterRelay(
    id: relayID, origins: ["https://relay.example.com", "https://relay.example.net:8443"])
  let encoded = try fleet.encode(genesis)
  #expect(try JSONDecoder().decode(RosterDocument.self, from: encoded) == genesis)
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
}

/// Which uses each kind may carry, beside a relay record: the fixture's vault node (0), console (1), worker node (2)
/// and operator device (3), the device given another kind where `kind` says so. The worker holds no
/// `node.model.serve`, and may still be marked `serve`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (2, nil, [RelayUse.route, .push], true), (2, nil, [.route], true), (2, nil, [.push], true),
    (2, nil, [.client], false), (2, nil, [.client, .route, .push], false),
    (2, nil, [.serve], true), (2, nil, [.route, .push, .serve], true), (2, nil, [.client, .serve], false),
    (0, nil, [.push], true), (0, nil, [.route], false), (0, nil, [.route, .push], false),
    (0, nil, [.client], false), (0, nil, [.serve], false), (0, nil, [.push, .serve], false),
    (1, nil, [.client], false), (1, nil, [.route], false), (1, nil, [.push], false),
    (1, nil, [.serve], false),
    (3, nil, [.client], true), (3, nil, [.route], false), (3, nil, [.push], false), (3, nil, [.serve], false),
    (3, IdentityKind.clientDevice, [.client], true), (3, .clientDevice, [.route], false),
    (3, .clientDevice, [.push], false), (3, .clientDevice, [.client, .push], false),
    (3, .clientDevice, [.serve], false), (3, .clientDevice, [.client, .serve], false),
    (3, .agent, [.client], false), (3, .agent, [.route], false), (3, .agent, [.push], false),
    (3, .agent, [.serve], false),
  ] as [(Int, IdentityKind?, [RelayUse], Bool)])
func relayUsesFollowTheIdentitysKind(index: Int, kind: IdentityKind?, uses: [RelayUse], accepted: Bool) throws
{
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  if let kind { genesis.identities[index].kind = kind }
  genesis.identities[index].relay = uses
  genesis.relay = relayRecord
  if accepted {
    #expect(try verifyGenesis(genesis, fleet).document.identities[index].relay == uses)
  } else {
    #expect(throws: RosterRejection.invalidRelayUse, "\(index) \(uses)") { try verifyGenesis(genesis, fleet) }
  }
}

/// A mark lists each use at most once, in the order client, route, push, serve, and is never empty, even beside a
/// relay record.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    [RelayUse](), [.push, .route], [.route, .route], [.push, .push], [.route, .push, .push],
    [.push, .route, .push], [.serve, .push], [.serve, .route], [.serve, .serve], [.route, .serve, .push],
  ])
func relayUsesAreOrderedUniqueAndNeverEmpty(uses: [RelayUse]) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].relay = uses
  genesis.relay = relayRecord
  #expect(throws: RosterRejection.invalidRelayUse, "\(uses)") { try verifyGenesis(genesis, fleet) }
}

/// A mark has only known uses, and is absent rather than `null`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("null", RosterRejection.unknownField), (#"["relay"]"#, .malformedBody), (#"["Route"]"#, .malformedBody),
    (#"["Serve"]"#, .malformedBody),
    (#"["route",null]"#, .malformedBody), (#"[1]"#, .malformedBody), (#""route""#, .malformedBody),
    (#"{"route":true}"#, .malformedBody),
  ])
func malformedRelayMarksAreRefused(mark: String, expected: RosterRejection) throws {
  let fleet = try RosterFixture()
  var json = try #require(
    try JSONSerialization.jsonObject(with: try fleet.encode(fleet.genesis())) as? [String: Any])
  var identities = try #require(json["identities"] as? [[String: Any]])
  identities[2]["relay"] = try JSONSerialization.jsonObject(with: Data(mark.utf8), options: .fragmentsAllowed)
  json["identities"] = identities
  let body = try JSONSerialization.data(withJSONObject: json)
  #expect(throws: expected) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
  }
}

/// Each identity's mark is checked in document order, after its caps and bindings and before its keys, so every
/// mark is checked before the relay record.
@Test(.timeLimit(.minutes(1))) func relayMarksAreCheckedAfterTheBindingsAndBeforeTheKeys() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].relay = [.client]
  var badRecord = genesis
  badRecord.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com:443"])
  var badBounds = genesis
  badBounds.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4))
  var duplicateKey = genesis
  duplicateKey.identities[2].identityKey.publicKey = genesis.identities[0].identityKey.publicKey
  var laterBadLabel = genesis
  laterBadLabel.identities[3].labels = ["two words"]
  var unknownRole = genesis
  unknownRole.identities[2].bindings[0].role = "missing"
  var missingCaps = genesis
  missingCaps.identities[2].capacityCaps = nil
  var earlierBadLabel = genesis
  earlierBadLabel.identities[0].labels = ["two words"]
  for (document, expected) in [
    (badRecord, RosterRejection.invalidRelayUse), (badBounds, .invalidRelayUse),
    (duplicateKey, .invalidRelayUse),
    (laterBadLabel, .invalidRelayUse), (unknownRole, .unknownRole), (missingCaps, .missingCapacityCaps),
    (earlierBadLabel, .invalidName),
  ] {
    #expect(throws: expected) { try verifyGenesis(document, fleet) }
  }
}

/// Every mark needs the roster's own relay record: one left behind when the record is removed would be admitted
/// again by any record added later, whatever its id.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (0, nil, [RelayUse.push]), (2, nil, [.route]), (2, nil, [.push]), (2, nil, [.route, .push]),
    (3, nil, [.client]), (3, IdentityKind.clientDevice, [.client]),
  ] as [(Int, IdentityKind?, [RelayUse])])
func relayMarksNeedTheRostersRelayRecord(index: Int, kind: IdentityKind?, uses: [RelayUse]) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  if let kind { genesis.identities[index].kind = kind }
  genesis.identities[index].relay = uses
  #expect(throws: RosterRejection.invalidRelayUse, "\(index) \(uses)") { try verifyGenesis(genesis, fleet) }
  genesis.relay = relayRecord
  #expect(try verifyGenesis(genesis, fleet).document.identities[index].relay == uses)
}

/// A roster that drops the relay record clears every mark in the same change: an earlier roster's record carries
/// no later roster's marks, when a roster arrives and when a stored chain is verified again.
@Test(.timeLimit(.minutes(1))) func droppingTheRelayRecordClearsEveryMark() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier()
  var genesis = try fleet.genesis()
  genesis.identities[0].relay = [.push]
  genesis.identities[2].relay = [.route, .push]
  genesis.identities[3].relay = [.client]
  genesis.relay = relayRecord
  let firstObject = try fleet.signedByDevelopmentKey(genesis)
  let first = try verifier.verify(firstObject, current: nil, highestEpochSeen: 0)
  let reloaded = try verifier.reverify(firstObject, current: nil)
  var dropped = first.document
  dropped.version = 2
  dropped.previousHash = first.contentHash
  dropped.relay = nil
  // Every mark kept, then each one alone.
  let marked = [0, 2, 3]
  let keptMarks = [marked] + marked.map { [$0] }
  for kept in keptMarks {
    var document = dropped
    for index in marked where !kept.contains(index) { document.identities[index].relay = nil }
    let object = try fleet.signedByDevelopmentKey(document, rosterVersion: 1)
    #expect(throws: RosterRejection.invalidRelayUse, "\(kept)") {
      try verifier.verify(object, current: first, highestEpochSeen: 1)
    }
    #expect(throws: RosterRejection.invalidRelayUse, "\(kept)") {
      try verifier.reverify(object, current: reloaded)
    }
  }
  for index in dropped.identities.indices { dropped.identities[index].relay = nil }
  let cleared = try verifier.verify(
    try fleet.signedByDevelopmentKey(dropped, rosterVersion: 1), current: first, highestEpochSeen: 1)
  #expect(cleared.document.relay == nil)
  #expect(cleared.document.identities.allSatisfy { $0.relay == nil })
}

/// A mark without a record is refused at its own identity, in document order after its bindings: after any fault
/// of an earlier identity or of its own bindings, and before any fault of a later identity, of the keys, the
/// scheduling bounds or liveness. A record that is there, however malformed, carries the marks, and is refused as
/// itself.
@Test(.timeLimit(.minutes(1))) func aMarkWithoutARecordIsRefusedAtItsIdentity() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].relay = [.route]
  var earlierBadLabel = genesis
  earlierBadLabel.identities[0].labels = ["two words"]
  var unknownRole = genesis
  unknownRole.identities[2].bindings[0].role = "missing"
  var laterBadLabel = genesis
  laterBadLabel.identities[3].labels = ["two words"]
  var duplicateKey = genesis
  duplicateKey.identities[2].identityKey.publicKey = genesis.identities[0].identityKey.publicKey
  var badBounds = genesis
  badBounds.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4))
  var noConsole = genesis
  noConsole.identities[1].status = .suspended
  var badRecord = genesis
  badRecord.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com:443"])
  for (document, expected) in [
    (genesis, RosterRejection.invalidRelayUse), (earlierBadLabel, .invalidName), (unknownRole, .unknownRole),
    (laterBadLabel, .invalidRelayUse), (duplicateKey, .invalidRelayUse),
    (badBounds, .invalidRelayUse), (noConsole, .invalidRelayUse), (badRecord, .invalidRelay),
  ] {
    #expect(throws: expected) { try verifyGenesis(document, fleet) }
  }
}

/// Marks round-trip, and an identity without one has no `relay` member, so every roster made before them is
/// encoded as it was.
@Test(.timeLimit(.minutes(1))) func relayMarksRoundTripAndAreOmittedWhenAbsent() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  let without = try #require(try JSONSerialization.jsonObject(with: fleet.encode(genesis)) as? [String: Any])
  let identities = try #require(without["identities"] as? [[String: Any]])
  #expect(identities.allSatisfy { $0["relay"] == nil })
  genesis.identities[0].relay = [.push]
  genesis.identities[2].relay = [.route, .push]
  genesis.identities[3].relay = [.client]
  genesis.relay = relayRecord
  let encoded = try fleet.encode(genesis)
  let with = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
  let marked = try #require(with["identities"] as? [[String: Any]])
  #expect(marked[2]["relay"] as? [String] == ["route", "push"])
  #expect(try JSONDecoder().decode(RosterDocument.self, from: encoded) == genesis)
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
}

/// Keys for the client devices of ``markedGenesis(_:devices:)``, generated once per process: enough for one more
/// marked identity than an admission record lists.
private let deviceKeys = Result { try (0..<257).map { _ in try SoftwareCompositeSigningKey() } }

/// A client device marked `client`, holding the `index`th of ``deviceKeys``.
private func markedDevice(_ index: Int) throws -> RosterIdentity {
  RosterIdentity(
    id: "device-\(index)", kind: .clientDevice, owner: "operator",
    identityKey: RosterPublicKey(
      publicKey: try deviceKeys.get()[index].publicKey.rawRepresentation,
      protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
    presenceKey: nil, deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil,
    relay: [.client])
}

/// The fixture's genesis beside a relay record, with a mark of every use, the vault node's push, the worker's route
/// and the laptop's client, then `devices` client devices marked `client`: `devices` + 3 marked identities.
private func markedGenesis(_ fleet: RosterFixture, devices: Int) throws -> RosterDocument {
  var genesis = try fleet.genesis()
  genesis.identities[0].relay = [.push]
  genesis.identities[2].relay = [.route]
  genesis.identities[3].relay = [.client]
  genesis.identities += try (0..<devices).map(markedDevice)
  genesis.relay = relayRecord
  return genesis
}

/// At most 256 identities carry a relay mark, the most an admission record lists, whatever their uses: a roster at
/// the limit is accepted, and the mark of the vault node (push), the worker (route) or the laptop (client) beyond it
/// is refused.
@Test(.timeLimit(.minutes(1)), arguments: [0, 2, 3])
func relayMarksAreCountedToTheAdmissionLimit(lastMarked index: Int) throws {
  let fleet = try RosterFixture()
  var genesis = try markedGenesis(fleet, devices: 254)
  #expect(genesis.identities.filter { $0.relay != nil }.count == 257)
  #expect(throws: RosterRejection.invalidRelayUse, "\(index)") { try verifyGenesis(genesis, fleet) }
  genesis.identities[index].relay = nil
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
}

/// A `serve` mark counts to the limit like any other, though no admission record lists it.
@Test(.timeLimit(.minutes(1))) func aServeMarkCountsToTheAdmissionLimit() throws {
  let fleet = try RosterFixture()
  var genesis = try markedGenesis(fleet, devices: 253)
  genesis.identities[2].relay = [.serve]
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
  var gateway = try markedDevice(253)
  gateway.kind = .node
  gateway.capacityCaps = CapacityCaps(memoryBytes: 64 << 30, cpuMillis: 16_000)
  gateway.relay = [.serve]
  genesis.identities.append(gateway)
  #expect(throws: RosterRejection.invalidRelayUse) { try verifyGenesis(genesis, fleet) }
}

/// Every marked identity counts, whatever its status or expiry, so whether a roster passes never depends on when it
/// is checked.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (IdentityStatus.revoked, nil), (.suspended, nil), (.active, Fixture.now - 1), (.active, Fixture.now + 1),
  ] as [(IdentityStatus, Int64?)])
func markedIdentitiesCountWhateverTheirStatusOrExpiry(status: IdentityStatus, expires: Int64?) throws {
  let fleet = try RosterFixture()
  var genesis = try markedGenesis(fleet, devices: 253)
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
  var device = try markedDevice(253)
  device.status = status
  device.expires = expires
  genesis.identities.append(device)
  #expect(throws: RosterRejection.invalidRelayUse) { try verifyGenesis(genesis, fleet) }
}

/// A revoked identity keeps its place under the limit until its mark is cleared, when a roster arrives and when a
/// stored chain is verified again.
@Test(.timeLimit(.minutes(1))) func clearingARevokedIdentitysMarkFreesItsPlace() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier()
  let firstObject = try fleet.signedByDevelopmentKey(try markedGenesis(fleet, devices: 253))
  let first = try verifier.verify(firstObject, current: nil, highestEpochSeen: 0)
  let reloaded = try verifier.reverify(firstObject, current: nil)
  var next = first.document
  next.version = 2
  next.previousHash = first.contentHash
  let revoked = try #require(next.identities.firstIndex { $0.id == "device-0" })
  next.identities[revoked].status = .revoked
  next.identities.append(try markedDevice(253))
  let kept = try fleet.signedByDevelopmentKey(next, rosterVersion: 1)
  #expect(throws: RosterRejection.invalidRelayUse) {
    try verifier.verify(kept, current: first, highestEpochSeen: 1)
  }
  #expect(throws: RosterRejection.invalidRelayUse) { try verifier.reverify(kept, current: reloaded) }
  next.identities[revoked].relay = nil
  let cleared = try fleet.signedByDevelopmentKey(next, rosterVersion: 1)
  #expect(try verifier.verify(cleared, current: first, highestEpochSeen: 1).document == next)
  #expect(try verifier.reverify(cleared, current: reloaded).document == next)
}

/// The marks are counted once every identity, its mark and its keys are checked, and before the release keys, so
/// before everything after the identities: the relay record, the scheduling bounds and liveness included.
@Test(.timeLimit(.minutes(1))) func theMarksAreCountedAfterTheIdentitiesAndBeforeTheReleaseKeys() throws {
  let fleet = try RosterFixture()
  let over = try markedGenesis(fleet, devices: 254)
  let last = over.identities.count - 1
  var laterBadLabel = over
  laterBadLabel.identities[last].labels = ["two words"]
  var laterDuplicateKey = over
  laterDuplicateKey.identities[last].identityKey.publicKey = over.identities[0].identityKey.publicKey
  var duplicateReleaseKey = over
  duplicateReleaseKey.releaseKeys[0].publicKey = over.identities[0].identityKey.publicKey
  var badBounds = over
  badBounds.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4))
  var badRecord = over
  badRecord.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com:443"])
  var noConsole = over
  noConsole.identities[1].status = .suspended
  for (document, expected) in [
    (laterBadLabel, RosterRejection.invalidName), (laterDuplicateKey, .duplicateKey),
    (duplicateReleaseKey, .invalidRelayUse), (badBounds, .invalidRelayUse), (badRecord, .invalidRelayUse),
    (noConsole, .invalidRelayUse),
  ] {
    #expect(throws: expected) { try verifyGenesis(document, fleet) }
  }
}

/// A repository scope entry is a repository name, `*`, or a prefix of one ending in `/` followed by `*`. A value no
/// job could name is refused rather than matching nothing, and a prefix ending part way through a segment is
/// refused since it also matches look-alike hosts, owners and names (docs/spec/roster.md, "Roles").
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("github.com/acme/app", true), ("github.com/acme/*", true), ("github.com/*", true), ("*", true),
    ("github.com*", false), ("git*", false), ("github.com/acme*", false), ("github.com/acme/app-*", false),
    ("GitHub.com/acme/app", false), ("github.com/Acme/*", false), ("github.com/../app", false),
    ("github.com/./*", false), ("github.com/acme", false), ("github.com/acme/app/x", false),
    ("github.com/acme/app/*", false), ("github.com//app", false), ("github.com/acme/app?x", false),
    ("github.com/acme/a%20b", false),
  ])
func repositoryScopeEntriesFollowTheRepositoryGrammar(entry: String, accepted: Bool) throws {
  let fleet = try RosterFixture()
  for inBinding in [false, true] {
    var genesis = try fleet.genesis()
    let scope = GrantScope(repos: [entry])
    genesis.roles.append(
      RosterRole(
        name: "repo-submitter", builtin: false,
        grants: [Grant(permission: "jobs.submit", scope: inBinding ? GrantScope() : scope, condition: .none)])
    )
    if inBinding {
      genesis.identities[3].bindings = [RoleBinding(role: "repo-submitter", scope: scope, expires: nil)]
    }
    let verify = {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
    }
    if accepted {
      _ = try verify()
    } else {
      #expect(throws: RosterRejection.invalidPattern, "\(entry)") { try verify() }
    }
  }
}

/// A binding may narrow only dimensions some cataloged permission of its role has. A permission outside the
/// catalog has none, so it never makes a narrowing allowed.
@Test(.timeLimit(.minutes(1))) func aBindingMayNarrowOnlyDimensionsItsRolesPermissionsHave() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].bindings[0].scope = GrantScope(endpoints: ["/v1/jobs"], own: true)
  #expect(throws: RosterRejection.scopeNotAllowed) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
  genesis.identities[2].bindings[0].scope = nil
  genesis.identities[3].bindings[0].scope = GrantScope(
    jobClasses: ["build"], tiers: ["routine"], repos: ["github.com/acme/app"])
  _ = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  genesis.identities[3].bindings[0].scope = GrantScope(own: true)
  #expect(throws: RosterRejection.scopeNotAllowed) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
  // The dimensions of every grant of the role count, not only the first's.
  genesis.identities[3].bindings[0].scope = nil
  genesis.roles.append(
    RosterRole(
      name: "beater-runner", builtin: false,
      grants: ["node.heartbeat", "node.jobs.run"].map {
        Grant(permission: $0, scope: GrantScope(), condition: .none)
      }))
  genesis.identities[2].bindings = [
    RoleBinding(role: "beater-runner", scope: GrantScope(nodeLabels: ["apple-*"]), expires: nil)
  ]
  _ = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
}

@Test(.timeLimit(.minutes(1))) func theWorkerRoleIsBuiltInAndNodePermissionsBindToNodes() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(
    RosterRole(
      name: "worker", builtin: true,
      grants: ["node.jobs.run", "node.heartbeat", "node.results.report"].map {
        Grant(permission: $0, scope: GrantScope(), condition: .none)
      }))
  genesis.roles.remove(at: 1)
  genesis.identities[2].bindings = [
    RoleBinding(
      role: "worker", scope: GrantScope(jobClasses: ["build-*"], nodeLabels: ["apple-*"]), expires: nil)
  ]
  _ = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  // None of the node permissions has `own`.
  genesis.identities[2].bindings[0].scope?.own = true
  #expect(throws: RosterRejection.scopeNotAllowed) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

/// The coordinator's role: carrying ciphertext, which only a node may be bound to, and reading the roster.
func coordinatorRole() -> RosterRole {
  RosterRole(
    name: "coordinator", builtin: true,
    grants: ["node.route", "roster.read"].map { Grant(permission: $0, scope: GrantScope(), condition: .none) }
  )
}

@Test(.timeLimit(.minutes(1))) func theCoordinatorRoleIsBuiltInAndBindsToANode() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(coordinatorRole())
  genesis.identities[2].bindings = [RoleBinding(role: "coordinator", scope: nil, expires: nil)]
  _ = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  // `node.route` takes no scope.
  genesis.identities[2].bindings[0].scope = GrantScope(nodeLabels: ["apple-*"])
  #expect(throws: RosterRejection.scopeNotAllowed) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

/// Only a node may route: an operator device or a console bound to `node.route` could otherwise pose as the
/// coordinator.
@Test(.timeLimit(.minutes(1)), arguments: [1, 3])
func nodeRouteBoundToANonNodeIsRefused(identity index: Int) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(coordinatorRole())
  genesis.identities[index].bindings.append(RoleBinding(role: "coordinator", scope: nil, expires: nil))
  #expect(throws: RosterRejection.nodeOnlyPermissionBoundToNonNode) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func nodeRouteIsNodeOnlyWithNoFloorAndNoScopes() throws {
  let route = try #require(Permission.catalog.first { $0.name == "node.route" })
  #expect(route == .nodeRoute)
  #expect(route.boundTo == .nodesOnly)
  #expect(route.floor == .condition(.none))
  #expect(route.scopes.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func theModelPermissionsAreCataloged() {
  #expect(Permission.modelInvoke.name == "model.invoke")
  #expect(Permission.modelInvoke.scopes == [.modelRoutes])
  #expect(Permission.modelInvoke.floor == .condition(.none))
  #expect(Permission.modelInvoke.boundTo == .devicesOnly)
  #expect(Permission.nodeModelServe.name == "node.model.serve")
  #expect(Permission.nodeModelServe.scopes.isEmpty)
  #expect(Permission.nodeModelServe.floor == .condition(.none))
  #expect(Permission.nodeModelServe.boundTo == .nodesOnly)
  #expect(Permission.modelUsageRead.name == "model.usage.read")
  #expect(Permission.modelUsageRead.scopes == [.own])
  #expect(Permission.modelUsageRead.floor == .condition(.none))
  #expect(Permission.modelUsageRead.boundTo == .anyone)
}

/// Each binding class against each kind of identity.
@Test(.timeLimit(.minutes(1))) func eachBindingClassAllowsItsKinds() {
  let kinds: [IdentityKind] = [.operatorDevice, .clientDevice, .agent, .node, .console]
  #expect(kinds.filter(BindingClass.anyone.allows) == kinds)
  #expect(kinds.filter(BindingClass.nodesOnly.allows) == [.node])
  #expect(kinds.filter(BindingClass.devicesOnly.allows) == [.operatorDevice, .clientDevice])
}

/// A role holding `model.invoke`, on the routes it names.
private func modelUser(_ routes: [String]? = ["fleet-*", "local"]) -> RosterRole {
  RosterRole(
    name: "model-user", builtin: false,
    grants: [Grant(permission: "model.invoke", scope: GrantScope(modelRoutes: routes), condition: .none)])
}

/// The built-in gateway role, as docs/permissions.md writes it out.
func modelGatewayRole() -> RosterRole {
  RosterRole(
    name: "model-gateway", builtin: true,
    grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
      Grant(permission: $0, scope: GrantScope(), condition: .none)
    })
}

/// `model.invoke` binds only to the devices people hold: the fixture's operator device (3), given another kind
/// where `kind` says so, or another identity of the fixture.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (3, nil, true), (3, IdentityKind.clientDevice, true), (3, .agent, false), (2, nil, false),
    (1, nil, false),
  ] as [(Int, IdentityKind?, Bool)])
func modelInvokeBindsOnlyToDevices(index: Int, kind: IdentityKind?, accepted: Bool) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(modelUser())
  if let kind { genesis.identities[index].kind = kind }
  genesis.identities[index].bindings.append(RoleBinding(role: "model-user", scope: nil, expires: nil))
  if accepted {
    #expect(try verifyGenesis(genesis, fleet).document == genesis)
  } else {
    #expect(throws: RosterRejection.deviceOnlyPermissionBoundToNonDevice, "\(index)") {
      try verifyGenesis(genesis, fleet)
    }
  }
}

/// A route entry is a route name or a prefix of one followed by `*`; the list is never empty; only `model.invoke`
/// has the dimension, in a grant or a binding's narrowing.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["local"], nil), (["fleet-*", "local"], nil), (["*"], nil), (["fle*et"], RosterRejection.invalidPattern),
    (["*-large"], .invalidPattern), (["two words"], .invalidPattern), ([], .emptyScopeList),
  ] as [([String], RosterRejection?)])
func modelRoutesAreRouteNamesOrPrefixes(routes: [String], expected: RosterRejection?) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(modelUser(routes))
  genesis.identities[3].bindings.append(RoleBinding(role: "model-user", scope: nil, expires: nil))
  if let expected {
    #expect(throws: expected, "\(routes)") { try verifyGenesis(genesis, fleet) }
  } else {
    #expect(try verifyGenesis(genesis, fleet).document == genesis)
  }
}

@Test(.timeLimit(.minutes(1))) func onlyModelInvokeTakesModelRoutes() throws {
  let fleet = try RosterFixture()
  let routes = GrantScope(modelRoutes: ["local"])
  for permission in ["node.model.serve", "model.usage.read", "jobs.status.read"] {
    var genesis = try fleet.genesis()
    genesis.roles.append(
      RosterRole(
        name: "routed", builtin: false,
        grants: [Grant(permission: permission, scope: routes, condition: .none)]))
    #expect(throws: RosterRejection.scopeNotAllowed, "\(permission)") { try verifyGenesis(genesis, fleet) }
  }
  // A binding narrows routes only on a role that has them.
  var genesis = try fleet.genesis()
  genesis.roles.append(modelUser(nil))
  genesis.identities[3].bindings.append(RoleBinding(role: "model-user", scope: routes, expires: nil))
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
  genesis.identities[3].bindings[0].scope = routes
  #expect(throws: RosterRejection.scopeNotAllowed) { try verifyGenesis(genesis, fleet) }
  // A permission the engine does not know restricts any dimension, and loads.
  genesis = try fleet.genesis()
  genesis.roles.append(
    RosterRole(
      name: "future", builtin: false,
      grants: [Grant(permission: "model.invoke.batch", scope: routes, condition: .device)]))
  genesis.identities[2].bindings.append(RoleBinding(role: "future", scope: nil, expires: nil))
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
}

@Test(.timeLimit(.minutes(1))) func theModelGatewayRoleIsBuiltInAndBindsToANode() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(modelGatewayRole())
  genesis.identities[2].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
  for index in [1, 3] {
    var other = genesis
    other.identities[index].bindings.append(RoleBinding(role: "model-gateway", scope: nil, expires: nil))
    #expect(throws: RosterRejection.nodeOnlyPermissionBoundToNonNode) { try verifyGenesis(other, fleet) }
  }
  // Only the engine's name is built in.
  for name in ["model_gateway", "model-gateways", "Model-gateway"] {
    var misspelled = genesis
    misspelled.roles[misspelled.roles.count - 1].name = name
    misspelled.identities[2].bindings[0].role = name
    #expect(throws: RosterRejection.invalidBuiltinRole, "\(name)") { try verifyGenesis(misspelled, fleet) }
  }
}

@Test(
  .timeLimit(.minutes(1)), arguments: [GrantCondition.device, .vault, .console])
func nodeModelServeTakesNoCondition(condition: GrantCondition) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles.append(
    RosterRole(
      name: "server", builtin: false,
      grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: condition)]))
  #expect(throws: RosterRejection.conditionNotAllowed) { try verifyGenesis(genesis, fleet) }
}

/// The fixture's worker node bound to the coordinator's role and the gateway's, by `bindings`.
private func routingAndServing(
  _ fleet: RosterFixture,
  bindings: [RoleBinding] = ["coordinator", "model-gateway"].map {
    RoleBinding(role: $0, scope: nil, expires: nil)
  }
) throws -> RosterDocument {
  var genesis = try fleet.genesis()
  genesis.roles += [coordinatorRole(), modelGatewayRole()]
  genesis.identities[2].bindings = bindings
  return genesis
}

/// Under production trust, the coordinator and a gateway are separate identities, whichever roles carry the two
/// permissions and whatever the bindings' expiry; under development trust, one identity may be both.
@Test(.timeLimit(.minutes(1))) func routeAndServeAreNeverSharedUnderProduction() throws {
  let fleet = try RosterFixture()
  var oneRole = try fleet.genesis()
  oneRole.roles.append(
    RosterRole(
      name: "both", builtin: false,
      grants: ["node.route", "node.model.serve"].map {
        Grant(permission: $0, scope: GrantScope(), condition: .none)
      }
    ))
  oneRole.identities[2].bindings = [RoleBinding(role: "both", scope: nil, expires: nil)]
  let expired = try routingAndServing(
    fleet,
    bindings: [
      RoleBinding(role: "coordinator", scope: nil, expires: nil),
      RoleBinding(role: "model-gateway", scope: nil, expires: Fixture.now - 1),
    ])
  for document in [try routingAndServing(fleet), oneRole, expired] {
    #expect(throws: RosterRejection.routeAndServeShared) {
      try fleet.productionVerifier().verify(
        try fleet.signedByVaultAndConsole(document, rosterVersion: 0), current: nil, highestEpochSeen: 0)
    }
    #expect(try verifyGenesis(document, fleet).document == document)
  }
  // Each alone, under production.
  for role in ["coordinator", "model-gateway"] {
    let document = try routingAndServing(fleet, bindings: [RoleBinding(role: role, scope: nil, expires: nil)])
    _ = try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(document, rosterVersion: 0), current: nil, highestEpochSeen: 0)
  }
}

/// No vault node serves, under either trust, whatever the binding's expiry; a vault node may still be bound to the
/// coordinator's role.
@Test(.timeLimit(.minutes(1)), arguments: [nil, Fixture.now - 1] as [Int64?])
func aVaultNodeNeverServes(expires: Int64?) throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles += [coordinatorRole(), modelGatewayRole()]
  genesis.identities[0].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: expires)]
  #expect(throws: RosterRejection.vaultNodeServes) { try verifyGenesis(genesis, fleet) }
  #expect(throws: RosterRejection.vaultNodeServes) {
    try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(genesis, rosterVersion: 0), current: nil, highestEpochSeen: 0)
  }
  genesis.identities[0].bindings = [RoleBinding(role: "coordinator", scope: nil, expires: expires)]
  #expect(try verifyGenesis(genesis, fleet).document == genesis)
}

/// The serving rules come after every binding of an identity, the vault node's before the shared identity's, and
/// before its relay mark.
@Test(.timeLimit(.minutes(1))) func theServingRulesFollowTheBindingsAndPrecedeTheMark() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.roles += [coordinatorRole(), modelGatewayRole(), modelUser()]
  genesis.identities[0].bindings = ["coordinator", "model-gateway"].map {
    RoleBinding(role: $0, scope: nil, expires: nil)
  }
  genesis.identities[0].relay = [.client]
  #expect(throws: RosterRejection.vaultNodeServes) {
    try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(genesis, rosterVersion: 0), current: nil, highestEpochSeen: 0)
  }
  genesis.identities[0].bindings.append(RoleBinding(role: "model-user", scope: nil, expires: nil))
  #expect(throws: RosterRejection.deviceOnlyPermissionBoundToNonDevice) { try verifyGenesis(genesis, fleet) }
}

/// Caps are fixed keys, so a misspelled cap is refused rather than ignored; a missing required cap has its own
/// reason.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"memory_bytes":1,"cpu_millis":1,"gpu":1}"#, RosterRejection.unknownField),
    (#"{"cpu_millis":1}"#, .missingCapacityCaps), (#"{"memory_bytes":1,"cpu_millis":null}"#, .unknownField),
    (#"{"memory_bytes":"1","cpu_millis":1}"#, .malformedBody),
  ])
func malformedCapacityCapsAreRefused(caps: String, expected: RosterRejection) throws {
  let fleet = try RosterFixture()
  var json = try #require(
    try JSONSerialization.jsonObject(with: try fleet.encode(fleet.genesis())) as? [String: Any])
  var identities = try #require(json["identities"] as? [[String: Any]])
  identities[2]["capacity_caps"] = try JSONSerialization.jsonObject(with: Data(caps.utf8))
  json["identities"] = identities
  let body = try JSONSerialization.data(withJSONObject: json)
  #expect(throws: expected) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func integersAboveTheIJSONLimitAreRefused() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.epoch = 1 << 53
  #expect(throws: RosterRejection.integerOutOfRange) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  }
  genesis.epoch = (1 << 53) - 1
  _ = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
}

@Test(.timeLimit(.minutes(1))) func unknownFieldsAreRefused() throws {
  let fleet = try RosterFixture()
  let encoded = try fleet.encode(fleet.genesis())
  var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
  var tiers = try #require(json["tiers"] as? [[String: Any]])
  tiers[0]["deny"] = true
  json["tiers"] = tiers
  let body = try JSONSerialization.data(withJSONObject: json)
  #expect(throws: RosterRejection.unknownField) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
  }
}

// RFC 7493 (I-JSON): no duplicate member names, compared after unescaping, at any depth.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#""version":1"#, #""version":1,"version":2"#),
    (#""version":1"#, #""version":1,"\u0076ersion":2"#),
    (#""name":"routine""#, #""name":"routine","name":"sensitive""#),
  ])
func duplicateMemberNamesAreRefused(original: String, duplicated: String) throws {
  let fleet = try RosterFixture()
  let encoded = String(decoding: try fleet.encode(fleet.genesis()), as: UTF8.self)
  #expect(encoded.contains(original))
  let body = Data(encoded.replacingOccurrences(of: original, with: duplicated).utf8)
  #expect(throws: RosterRejection.duplicateMemberName) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func numbersWithAFractionOrExponentAreRefused() throws {
  let fleet = try RosterFixture()
  let encoded = String(decoding: try fleet.encode(fleet.genesis()), as: UTF8.self)
  #expect(encoded.contains(#""version":1"#))
  for written in ["1.0", "1e0", "1E+0", "10e-1"] {
    let body = Data(encoded.replacingOccurrences(of: #""version":1"#, with: #""version":"# + written).utf8)
    #expect(throws: RosterRejection.nonIntegerNumber) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(body: body), current: nil, highestEpochSeen: 0)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func nonASCIIMemberNamesAreRefused() throws {
  let fleet = try RosterFixture()
  for body in [#"{"v\#u{E9}rsion":1}"#, #"{"vérsion":1}"#, #"{"a":{"😀":1}}"#] {
    #expect(throws: RosterRejection.nonASCIIMemberName) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(body: Data(body.utf8)), current: nil, highestEpochSeen: 0)
    }
  }
}

/// A key is a byte member, so canonical base64 alone spells it (docs/spec/signed-object.md, "Conventions"): the same
/// key with an unused bit of its base64 set, which `Data(base64Encoded:)` alone reads as the same bytes, is refused.
@Test(.timeLimit(.minutes(1))) func aKeyNotInCanonicalBase64IsRefused() throws {
  let fleet = try RosterFixture()
  // Unescaped, `\/` is `/`, so each key reads as the base64 it decodes from.
  let encoded = String(decoding: try fleet.encode(fleet.genesis()), as: UTF8.self)
    .replacingOccurrences(of: #"\/"#, with: "/")
  let member = try #require(encoded.firstRange(of: #/"public_key":"[A-Za-z0-9+/]+==/#))
  // A key's 2017 bytes leave the last character before the padding 4 unused bits, zero in canonical base64.
  let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
  let canonical = String(encoded[member].dropFirst(#""public_key":""#.count))
  var characters = Array(canonical)
  let last = characters.count - 3
  characters[last] = alphabet[try #require(alphabet.firstIndex(of: characters[last])) | 1]
  let spelled = String(characters)
  #expect(Data(base64Encoded: spelled) == Data(base64Encoded: canonical))
  let body = encoded.replacingOccurrences(of: canonical, with: spelled)
  #expect(throws: RosterRejection.malformedBody) {
    try fleet.developmentVerifier().verify(
      try fleet.signedByDevelopmentKey(body: Data(body.utf8)), current: nil, highestEpochSeen: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func malformedBodyIsRefused() throws {
  let fleet = try RosterFixture()
  let tooDeep = "{\"a\":" + String(repeating: "[", count: 64) + String(repeating: "]", count: 64) + "}"
  for body in ["{\"version\":", "\u{FEFF}{}", "{} {}", "[1,]", "{\"a\":01}", "{\"a\":\"\\ud800\"}", tooDeep] {
    #expect(throws: RosterRejection.malformedBody) {
      try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(body: Data(body.utf8)), current: nil, highestEpochSeen: 0)
    }
  }
}

// MARK: - The roster as a signer directory

@Test(.timeLimit(.minutes(1))) func verifiedRosterResolvesItsIdentitiesForObjectVerification() throws {
  let fleet = try RosterFixture()
  var genesis = try fleet.genesis()
  genesis.identities[2].status = .suspended
  let roster = try fleet.developmentVerifier().verify(
    try fleet.signedByDevelopmentKey(genesis), current: nil, highestEpochSeen: 0)
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: fleet.clock, replayStore: InMemoryReplayStore())
  let fromOperator = try SignedObject.sign(
    header: try Fixture.header(signer: .rosterKey("laptop")), body: Fixture.body,
    signers: [.identity(.rosterKey("laptop"), fleet.operatorKey)])
  _ = try verifier.verify(
    fromOperator.encoded, expecting: try ObjectType(Fixture.objectType), signers: roster, highestEpochSeen: 1)
  let fromSuspended = try SignedObject.sign(
    header: try Fixture.header(signer: .rosterKey("worker-1")), body: Fixture.body,
    signers: [.identity(.rosterKey("worker-1"), fleet.worker)])
  #expect(throws: SignedObjectRejection.signerNotActive) {
    try verifier.verify(
      fromSuspended.encoded, expecting: try ObjectType(Fixture.objectType), signers: roster,
      highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func objectsVerifiedAgainstADevelopmentRosterAreMarked() throws {
  let fleet = try RosterFixture()
  let verifier = SignedObjectVerifier(
    policy: Fixture.policy(), clock: fleet.clock, replayStore: InMemoryReplayStore())
  for (roster, isDevelopment) in [
    (try fleet.developmentGenesis(), true), (try fleet.productionGenesis(), false),
  ] {
    let jobSpec = try SignedObject.sign(
      header: try Fixture.header(signer: .rosterKey("laptop")), body: Fixture.body,
      signers: [.identity(.rosterKey("laptop"), fleet.operatorKey)])
    let verified = try verifier.verify(
      jobSpec.encoded, expecting: try ObjectType(Fixture.objectType), signers: roster, highestEpochSeen: 1)
    #expect(verified.acceptedUnderDevelopmentKey == isDevelopment)
  }
}

// MARK: - Fixture

/// A small fleet: vault node, console, worker and an operator laptop, with throwaway keys.
struct RosterFixture {
  static let consoleOnly: Set<String> = ["roster.change", "vault.unseal"]
  /// Every fixture roster's expiry minus issued-at.
  static let lifetime: Int64 = 3600

  let developmentKey: SoftwareCompositeSigningKey
  let vaultNode: SoftwareCompositeSigningKey
  let console: SoftwareCompositeSigningKey
  let consolePresence: SoftwareCompositeSigningKey
  let worker: SoftwareCompositeSigningKey
  let operatorKey: SoftwareCompositeSigningKey
  let operatorPresence: SoftwareCompositeSigningKey
  let releaseKey: SoftwareCompositeSigningKey
  let clock = ManualClock(Fixture.now)

  enum KeySource {
    /// Keys generated once per process: most tests only need the fixture's keys to agree with its rosters.
    case shared
    /// Keys no other fixture holds, for a test that needs a fleet the subject has never seen.
    case fresh
  }

  private struct Keys: Sendable {
    let development: SoftwareCompositeSigningKey
    let vaultNode: SoftwareCompositeSigningKey
    let console: SoftwareCompositeSigningKey
    let consolePresence: SoftwareCompositeSigningKey
    let worker: SoftwareCompositeSigningKey
    let operatorKey: SoftwareCompositeSigningKey
    let operatorPresence: SoftwareCompositeSigningKey
    let release: SoftwareCompositeSigningKey

    init() throws {
      development = try SoftwareCompositeSigningKey()
      vaultNode = try SoftwareCompositeSigningKey()
      console = try SoftwareCompositeSigningKey()
      consolePresence = try SoftwareCompositeSigningKey()
      worker = try SoftwareCompositeSigningKey()
      operatorKey = try SoftwareCompositeSigningKey()
      operatorPresence = try SoftwareCompositeSigningKey()
      release = try SoftwareCompositeSigningKey()
    }
  }

  private static let sharedKeys = Result { try Keys() }

  init(keys source: KeySource = .shared) throws {
    let keys = try source == .shared ? Self.sharedKeys.get() : Keys()
    developmentKey = keys.development
    vaultNode = keys.vaultNode
    console = keys.console
    consolePresence = keys.consolePresence
    worker = keys.worker
    operatorKey = keys.operatorKey
    operatorPresence = keys.operatorPresence
    releaseKey = keys.release
  }

  func genesis() throws -> RosterDocument {
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func key(_ signingKey: SoftwareCompositeSigningKey) -> RosterPublicKey {
      RosterPublicKey(publicKey: signingKey.publicKey.rawRepresentation, protection: hardware)
    }
    func identity(
      _ id: String, _ kind: IdentityKind, _ identityKey: SoftwareCompositeSigningKey,
      presence: SoftwareCompositeSigningKey? = nil, roles: [String] = []
    ) -> RosterIdentity {
      RosterIdentity(
        id: id, kind: kind, owner: "operator", identityKey: key(identityKey),
        presenceKey: presence.map { key($0) }, deviceClass: "mac", labels: ["apple-silicon"],
        bindings: roles.map { RoleBinding(role: $0, scope: nil, expires: nil) }, status: .active,
        expires: nil,
        capacityCaps: kind == .node ? CapacityCaps(memoryBytes: 64 << 30, cpuMillis: 16_000) : nil)
    }
    return RosterDocument(
      fleetID: Fixture.fleet, version: 1, previousHash: nil, epoch: 1,
      minimumEngineVersion: SemanticVersion.engine.description,
      minimumSuite: 1,
      tiers: [
        RosterTier(name: "routine", ceremony: .auto), RosterTier(name: "sensitive", ceremony: .deploy),
      ],
      roles: [
        RosterRole(
          name: "operator-submit", builtin: true,
          grants: [
            Grant(
              permission: "jobs.submit",
              scope: GrantScope(tiers: ["routine"], repos: ["diamondgate/*"]), condition: .device)
          ]),
        RosterRole(
          name: "worker", builtin: false,
          grants: [Grant(permission: "jobs.lease", scope: GrantScope(), condition: .none)]),
      ],
      identities: [
        identity("vault-1", .node, vaultNode),
        identity("console-1", .console, console, presence: consolePresence),
        identity("worker-1", .node, worker, roles: ["worker"]),
        identity(
          "laptop", .operatorDevice, operatorKey, presence: operatorPresence, roles: ["operator-submit"]),
      ],
      vaultNodes: ["vault-1"],
      releaseKeys: [RosterReleaseKey(id: "release-1", publicKey: releaseKey.publicKey.rawRepresentation)],
      recoveryKey: nil)
  }

  func update(of current: VerifiedRoster) throws -> RosterDocument {
    var next = current.document
    next.version += 1
    next.previousHash = current.contentHash
    next.identities[2].labels.append("gpu-\(next.version)")
    return next
  }

  func encode(_ document: RosterDocument) throws -> Data { try JSONEncoder().encode(document) }

  func developmentVerifier(
    replayStore: InMemoryReplayStore = InMemoryReplayStore(),
    consoleOnly: Set<String> = RosterFixture.consoleOnly,
    engineVersion: String = SemanticVersion.engine.description
  ) throws -> RosterVerifier {
    RosterVerifier(
      fleetID: Fixture.fleet, audiences: ["fleet"],
      trust: .insecureDevelopment(developmentKey: developmentKey.publicKey),
      consoleOnlyPermissions: consoleOnly,
      clock: clock, replayStore: replayStore,
      engineVersion: try #require(SemanticVersion(engineVersion)))
  }

  func anchor() -> GenesisAnchor {
    GenesisAnchor(
      vaultNode: "vault-1", vaultNodeKey: vaultNode.publicKey, console: "console-1",
      consolePresenceKey: consolePresence.publicKey)
  }

  func productionVerifier(anchored: Bool = true) throws -> RosterVerifier {
    RosterVerifier(
      fleetID: Fixture.fleet, audiences: ["fleet"],
      trust: .production(genesisAnchor: anchored ? anchor() : nil),
      consoleOnlyPermissions: Self.consoleOnly, clock: clock, replayStore: InMemoryReplayStore())
  }

  func developmentGenesis() throws -> VerifiedRoster {
    try developmentVerifier().verify(try signedByDevelopmentKey(genesis()), current: nil, highestEpochSeen: 0)
  }

  func productionGenesis() throws -> VerifiedRoster {
    try productionVerifier().verify(
      try signedByVaultAndConsole(genesis(), rosterVersion: 0), current: nil, highestEpochSeen: 0)
  }

  func sign(
    _ document: RosterDocument, rosterVersion: UInt64, epoch: UInt64? = nil, signers: [ObjectSigner],
    issuedAt: Int64 = Fixture.now
  ) throws -> Data {
    try sign(
      body: encode(document), rosterVersion: rosterVersion, epoch: epoch ?? document.epoch, signers: signers,
      issuedAt: issuedAt)
  }

  /// The header lists the signers in the order given; the first must be the identity signer.
  func sign(
    body: Data, rosterVersion: UInt64, epoch: UInt64, signers: [ObjectSigner],
    uniqueID: UUID = SignedObjectHeader.newUniqueID(), issuedAt: Int64 = Fixture.now
  ) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster,
      fleetID: Fixture.fleet,
      uniqueID: uniqueID, issuedAt: issuedAt, expiresAt: issuedAt + RosterFixture.lifetime,
      epoch: epoch, rosterVersion: rosterVersion, signer: signers[0].reference,
      presenceSigner: signers.dropFirst().first?.reference, audience: "fleet")
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  func signedByDevelopmentKey(
    _ document: RosterDocument, rosterVersion: UInt64 = 0, epoch: UInt64? = nil,
    key: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try sign(
      document, rosterVersion: rosterVersion, epoch: epoch,
      signers: [.identity(.developmentKey, key ?? developmentKey)])
  }

  func signedByDevelopmentKey(body: Data) throws -> Data {
    try sign(body: body, rosterVersion: 0, epoch: 1, signers: [.identity(.developmentKey, developmentKey)])
  }

  func signedByVaultAndConsole(
    _ document: RosterDocument, rosterVersion: UInt64, issuedAt: Int64 = Fixture.now
  ) throws -> Data {
    try sign(
      document, rosterVersion: rosterVersion,
      signers: [
        .identity(.rosterKey("vault-1"), vaultNode), .presence(.rosterKey("console-1"), consolePresence),
      ], issuedAt: issuedAt)
  }
}

/// A node passes the compiled catalog's console-floored permissions to its roster verifier, never
/// configuration; none of today's catalog is one, and a node evaluates none.
@Test(.timeLimit(.minutes(1))) func theConsoleOnlyPermissionsAreTheCatalogsConsoleFloors() {
  #expect(Permission.consoleOnly.isEmpty)
  #expect(Permission.catalog.allSatisfy { $0.floor != .condition(.console) })
}
