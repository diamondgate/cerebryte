import CerebryteProtocol
import Foundation
import Testing

// A roster is accepted for its place in the chain, never for its age (docs/spec/signed-object.md, "Rosters").

/// One production verifier, its replay store kept across steps, as a node has.
private struct Chain {
  let fleet: RosterFixture
  let verifier: RosterVerifier

  init() throws {
    fleet = try RosterFixture()
    verifier = try fleet.productionVerifier()
  }

  var clock: ManualClock { fleet.clock }

  /// `document` signed by the vault node and the console at `issuedAt`, as the successor of `current`.
  func signed(_ document: RosterDocument, after current: VerifiedRoster?, issuedAt: Int64) throws -> Data {
    try fleet.signedByVaultAndConsole(
      document, rosterVersion: current?.rosterVersion ?? 0, issuedAt: issuedAt)
  }

  func accept(_ encoded: Data, after current: VerifiedRoster?) throws -> VerifiedRoster {
    try verifier.verify(encoded, current: current, highestEpochSeen: current?.document.epoch ?? 0)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func rostersLongPastTheirExpiryAreAcceptedInChainOrder() throws {
  let chain = try Chain()
  let genesis = try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now)
  chain.clock.set(TimeInterval(Fixture.now + RosterFixture.lifetime + 3 * 86_400))
  let first = try chain.accept(genesis, after: nil)
  let second = try chain.accept(
    try chain.signed(chain.fleet.update(of: first), after: first, issuedAt: Fixture.now + 60), after: first)
  let third = try chain.accept(
    try chain.signed(chain.fleet.update(of: second), after: second, issuedAt: Fixture.now + 120),
    after: second)
  #expect(third.document.version == 3)
  #expect(third.issuedAt == Fixture.now + 120)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aVaultNodeThatExpiredAfterSigningStillVouchesForWhatItSigned() throws {
  let chain = try Chain()
  let first = try chain.accept(
    try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now), after: nil)
  var expiring = try chain.fleet.update(of: first)
  expiring.identities[0].expires = Fixture.now + 600
  let second = try chain.accept(
    try chain.signed(expiring, after: first, issuedAt: Fixture.now + 60), after: first)
  let signedInTime = try chain.signed(
    chain.fleet.update(of: second), after: second, issuedAt: Fixture.now + 300)
  let signedLate = try chain.signed(
    chain.fleet.update(of: second), after: second, issuedAt: Fixture.now + 700)
  chain.clock.set(TimeInterval(Fixture.now + 1000))
  #expect(throws: RosterRejection.object(.signerExpired)) { try chain.accept(signedLate, after: second) }
  #expect(try chain.accept(signedInTime, after: second).document.version == 3)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func livenessIsJudgedAtTheRostersOwnIssuedAt() throws {
  let chain = try Chain()
  var genesis = try chain.fleet.genesis()
  genesis.identities[0].expires = Fixture.now + 600
  let first = try chain.signed(genesis, after: nil, issuedAt: Fixture.now)
  chain.clock.set(TimeInterval(Fixture.now + 1000))
  let current = try chain.accept(first, after: nil)
  var consoleExpiring = try chain.fleet.update(of: current)
  consoleExpiring.identities[0].expires = nil
  consoleExpiring.identities[1].expires = Fixture.now + 600
  let inTime = try chain.signed(consoleExpiring, after: current, issuedAt: Fixture.now + 60)
  #expect(try chain.accept(inTime, after: current).document.version == 2)

  let fresh = try Chain()
  let freshCurrent = try fresh.accept(
    try fresh.signed(fresh.fleet.genesis(), after: nil, issuedAt: Fixture.now), after: nil)
  var late = try fresh.fleet.update(of: freshCurrent)
  late.identities[1].expires = Fixture.now + 600
  fresh.clock.set(TimeInterval(Fixture.now + 700))
  #expect(throws: RosterRejection.noActiveConsole) {
    try fresh.accept(
      try fresh.signed(late, after: freshCurrent, issuedAt: Fixture.now + 700), after: freshCurrent)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAnchorIsJudgedAtTheGenesisRostersIssuedAt() throws {
  let chain = try Chain()
  var genesis = try chain.fleet.genesis()
  genesis.identities[1].expires = Fixture.now + 600
  genesis.identities.append(
    RosterIdentity(
      id: "console-2", kind: .console, owner: "operator",
      identityKey: RosterPublicKey(
        publicKey: try SoftwareCompositeSigningKey().publicKey.rawRepresentation,
        protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
      presenceKey: RosterPublicKey(
        publicKey: try SoftwareCompositeSigningKey().publicKey.rawRepresentation,
        protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
      deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil))
  let encoded = try chain.signed(genesis, after: nil, issuedAt: Fixture.now)
  chain.clock.set(TimeInterval(Fixture.now + 1000))
  #expect(try chain.accept(encoded, after: nil).document.version == 1)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFutureDatedRosterIsStillNotYetValid() throws {
  let chain = try Chain()
  let encoded = try chain.signed(
    chain.fleet.genesis(), after: nil, issuedAt: Fixture.now + SignedObjectVerifier.clockTolerance + 1)
  #expect(throws: RosterRejection.object(.notYetValid)) { try chain.accept(encoded, after: nil) }
}

// The successor of a roster the node never received names a newer roster than it holds.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aGapInTheChainIsAStaleRoster() throws {
  let chain = try Chain()
  let first = try chain.accept(
    try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now), after: nil)
  let second = try RosterChainLink(after: first, chain: chain)
  let third = try chain.signed(
    chain.fleet.update(of: second.roster), after: second.roster, issuedAt: Fixture.now)
  #expect(throws: RosterRejection.object(.rosterStale)) { try chain.accept(third, after: first) }
  #expect(try chain.accept(second.roster.encoded, after: first).document.version == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aForkIsRefusedByTheChain() throws {
  let chain = try Chain()
  let first = try chain.accept(
    try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now), after: nil)
  let adopted = try chain.accept(
    try chain.signed(chain.fleet.update(of: first), after: first, issuedAt: Fixture.now), after: first)
  var other = try chain.fleet.update(of: first)
  other.minimumEngineVersion = "0.1.1"
  let forkSameVersion = try chain.fleet.signedByVaultAndConsole(other, rosterVersion: 2)
  #expect(throws: RosterRejection.versionNotIncreasing) { try chain.accept(forkSameVersion, after: adopted) }
  var forkSuccessor = try chain.fleet.update(of: adopted)
  forkSuccessor.previousHash = try SignedObject(parsing: forkSameVersion).contentHash
  #expect(throws: RosterRejection.chainBroken) {
    try chain.accept(try chain.fleet.signedByVaultAndConsole(forkSuccessor, rosterVersion: 2), after: adopted)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRePresentedRosterIsReplayedWhileHeldThenRefusedByTheChain() throws {
  let chain = try Chain()
  let genesis = try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now)
  let first = try chain.accept(genesis, after: nil)
  let second = try chain.accept(
    try chain.signed(chain.fleet.update(of: first), after: first, issuedAt: Fixture.now), after: first)
  #expect(throws: RosterRejection.object(.replayed)) { try chain.accept(genesis, after: second) }
  chain.clock.set(
    TimeInterval(Fixture.now + RosterFixture.lifetime + SignedObjectVerifier.clockTolerance + 1))
  #expect(throws: RosterRejection.notBasedOnCurrentRoster) { try chain.accept(genesis, after: second) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aVerifiedRosterKeepsItsExactBytesAndIssuedAt() throws {
  let chain = try Chain()
  let encoded = try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now - 30)
  let roster = try chain.accept(encoded, after: nil)
  #expect(roster.encoded == encoded)
  #expect(roster.issuedAt == Fixture.now - 30)
}

// MARK: - Check and commit

@Test(.timeLimit(.minutes(1)), .diagRecorded) func checkingARosterRecordsNothingUntilItIsCommitted() throws {
  let fleet = try RosterFixture()
  let store = InMemoryReplayStore()
  let verifier = try fleet.developmentVerifier(replayStore: store)
  let encoded = try fleet.signedByDevelopmentKey(fleet.genesis())
  let checked = try verifier.check(encoded, current: nil, highestEpochSeen: 0)
  #expect(store.count == 0)
  var recorded: [ReplayKey] = []
  let roster = try verifier.commit(checked) { key, _, _ in
    recorded.append(key)
    return true
  }
  #expect(recorded == [ReplayKey(signer: .developmentKey, uniqueID: checked.object.header.uniqueID)])
  #expect(roster.contentHash == checked.object.contentHash)
  #expect(store.count == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckedRosterIsCommittedOnlyByItsVerifierAndOnlyOnce() throws {
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier()
  let checked = try verifier.check(
    try fleet.signedByDevelopmentKey(fleet.genesis()), current: nil, highestEpochSeen: 0)
  #expect(throws: RosterRejection.object(.checkedByAnotherVerifier)) {
    try fleet.developmentVerifier().commit(checked) { _, _, _ in true }
  }
  #expect(throws: RosterRejection.object(.replayed)) { try verifier.commit(checked) { _, _, _ in false } }
}

/// A roster accepted by a verifier of its own, standing for one the node under test never received.
private struct RosterChainLink {
  let roster: VerifiedRoster

  init(after current: VerifiedRoster, chain: Chain) throws {
    let elsewhere = try chain.fleet.productionVerifier()
    roster = try elsewhere.verify(
      try chain.signed(chain.fleet.update(of: current), after: current, issuedAt: Fixture.now),
      current: current,
      highestEpochSeen: current.document.epoch)
  }
}

// MARK: - Re-verifying a stored chain

/// Versions 1 to 3 accepted by `chain`'s verifier, as a node stores them.
private func storedChain(_ chain: Chain) throws -> [VerifiedRoster] {
  var rosters: [VerifiedRoster] = []
  for _ in 0..<3 {
    let current = rosters.last
    let document = try current.map { try chain.fleet.update(of: $0) } ?? chain.fleet.genesis()
    rosters.append(
      try chain.accept(try chain.signed(document, after: current, issuedAt: Fixture.now), after: current))
  }
  return rosters
}

private func reverified(_ stored: [Data], by verifier: RosterVerifier) throws -> VerifiedRoster? {
  var current: VerifiedRoster?
  for encoded in stored { current = try verifier.reverify(encoded, current: current) }
  return current
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStoredChainReverifiesThirtyDaysLaterThoughItsReplayRecordsAreHeld()
  throws
{
  let store = InMemoryReplayStore()
  let fleet = try RosterFixture()
  let verifier = try fleet.developmentVerifier(replayStore: store)
  var stored: [Data] = []
  var current: VerifiedRoster?
  for _ in 0..<3 {
    let document = try current.map { try fleet.update(of: $0) } ?? fleet.genesis()
    let encoded = try fleet.signedByDevelopmentKey(document, rosterVersion: current?.rosterVersion ?? 0)
    current = try verifier.verify(encoded, current: current, highestEpochSeen: current?.document.epoch ?? 0)
    stored.append(encoded)
  }
  #expect(store.count == 3)
  let head = try reverified(stored, by: verifier)
  #expect(head?.contentHash == current?.contentHash)
  fleet.clock.set(TimeInterval(Fixture.now + 30 * 86_400))
  #expect(try reverified(stored, by: verifier)?.document.version == 3)
  #expect(store.count == 3)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStoredChainReverifiesWithTheClockSteppedBack() throws {
  let chain = try Chain()
  let stored = try storedChain(chain).map(\.encoded)
  chain.clock.set(TimeInterval(Fixture.now - 600))
  #expect(try reverified(stored, by: chain.verifier)?.document.version == 3)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStoredChainIsReverifiedAgainstTheConfiguredTrust() throws {
  let chain = try Chain()
  let stored = try storedChain(chain).map(\.encoded)
  let otherFleet = try RosterFixture(keys: .fresh)
  #expect(throws: RosterRejection.object(.invalidSignature)) {
    try reverified(stored, by: try otherFleet.productionVerifier())
  }
  #expect(throws: RosterRejection.object(.unknownSigner)) {
    try reverified(stored, by: try otherFleet.developmentVerifier())
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTamperedStoredRosterIsRefused() throws {
  let chain = try Chain()
  var stored = try storedChain(chain).map(\.encoded)
  let parsed = try SignedObject(parsing: stored[1])
  // Length, protected header, body digest, length and salt come before the body.
  let bodyStart = 4 + parsed.encodedHeader.count + 32 + 4 + parsed.salt.count
  stored[1] = flipping(stored[1], at: bodyStart + 10)
  #expect(throws: RosterRejection.object(.bodyDigestMismatch)) { try reverified(stored, by: chain.verifier) }
}

/// A successor is never issued more than the clock tolerance before the roster it replaces, so a vault node
/// key cannot date a roster to before its own expiry once a roster issued more than the clock tolerance after
/// that expiry is current.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterIssuedBeforeItsPredecessorIsRefused() throws {
  let chain = try Chain()
  chain.clock.set(TimeInterval(Fixture.now + 700))
  let first = try chain.accept(
    try chain.signed(chain.fleet.genesis(), after: nil, issuedAt: Fixture.now), after: nil)
  let secondVaultNode = try SoftwareCompositeSigningKey()
  var next = try chain.fleet.update(of: first)
  next.identities.append(
    try RosterChainVectorGenerator.vaultNode("vault-2", key: secondVaultNode, like: next.identities[0]))
  next.vaultNodes.append("vault-2")
  next.identities[0].expires = Fixture.now + 300
  let second = try chain.accept(
    try chain.signed(next, after: first, issuedAt: Fixture.now + 600), after: first)
  // By the first vault node after it expired, dated to when it was still valid.
  let backdated = try chain.signed(chain.fleet.update(of: second), after: second, issuedAt: Fixture.now + 200)
  let earliest = Fixture.now + 600 - SignedObjectVerifier.clockTolerance
  func byVaultNode2(issuedAt: Int64) throws -> Data {
    try chain.fleet.sign(
      chain.fleet.update(of: second), rosterVersion: 2,
      signers: [
        .identity(.rosterKey("vault-2"), secondVaultNode),
        .presence(.rosterKey("console-1"), chain.fleet.consolePresence),
      ], issuedAt: issuedAt)
  }
  let justBefore = try byVaultNode2(issuedAt: earliest - 1)
  #expect(throws: RosterRejection.issuedBeforePredecessor) { try chain.accept(backdated, after: second) }
  #expect(throws: RosterRejection.issuedBeforePredecessor) { try chain.accept(justBefore, after: second) }
  #expect(throws: RosterRejection.issuedBeforePredecessor) {
    try chain.verifier.reverify(justBefore, current: second)
  }
  #expect(RosterRejection.issuedBeforePredecessor.reason == "issued_before_predecessor")
  let atEarliest = try byVaultNode2(issuedAt: earliest)
  #expect(try chain.verifier.reverify(atEarliest, current: second).issuedAt == earliest)
  #expect(try chain.accept(atEarliest, after: second).document.version == 3)
}
