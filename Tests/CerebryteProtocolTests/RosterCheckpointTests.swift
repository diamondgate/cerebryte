import CerebryteProtocol
import Foundation
import Testing

/// A production fleet at roster version 2, with a checkpoint verifier that keeps its replay store.
private struct Checkpoints {
  let fleet: RosterFixture
  let first: VerifiedRoster
  let current: VerifiedRoster
  let store = InMemoryReplayStore()

  init() throws {
    fleet = try RosterFixture()
    first = try fleet.productionGenesis()
    current = try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(fleet.update(of: first), rosterVersion: 1), current: first,
      highestEpochSeen: 1)
  }

  var verifier: RosterCheckpointVerifier {
    RosterCheckpointVerifier(
      fleetID: Fixture.fleet, trust: .production(genesisAnchor: fleet.anchor()), clock: fleet.clock,
      replayStore: store)
  }

  func signed(
    naming roster: VerifiedRoster? = nil, signers: [ObjectSigner]? = nil, issuedAt: Int64 = Fixture.now,
    lifetime: Int64 = 600, rosterVersion: UInt64? = nil, epoch: UInt64? = nil, body: Data? = nil,
    audience: String = RosterVerifier.audience, type: ObjectType = .rosterCheckpoint
  ) throws -> Data {
    let named = roster ?? current
    let signers = signers ?? [.identity(.rosterKey("vault-1"), fleet.vaultNode)]
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: Fixture.fleet,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: epoch ?? named.document.epoch, rosterVersion: rosterVersion ?? named.rosterVersion,
      signer: signers[0].reference, presenceSigner: signers.dropFirst().first?.reference, audience: audience)
    let body = try body ?? JSONEncoder().encode(CheckpointBody(rosterHash: named.contentHash))
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  func verify(_ encoded: Data) throws -> VerifiedCheckpoint {
    try verifier.verify(encoded, current: current, highestEpochSeen: current.document.epoch)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckpointByAVaultNodeNamingTheCurrentRosterIsAccepted() throws {
  let checkpoints = try Checkpoints()
  let encoded = try checkpoints.signed(issuedAt: Fixture.now - 30)
  let checkpoint = try checkpoints.verify(encoded)
  #expect(checkpoint.rosterVersion == 2)
  #expect(checkpoint.rosterHash == checkpoints.current.contentHash)
  #expect(checkpoint.issuedAt == Fixture.now - 30)
  #expect(checkpoint.encoded == encoded)
  #expect(!checkpoint.acceptedUnderDevelopmentKey)
  #expect(throws: RosterCheckpointRejection.object(.replayed)) { try checkpoints.verify(encoded) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckpointIsSignedByAVaultNodesIdentityKeyAlone() throws {
  let checkpoints = try Checkpoints()
  let fleet = checkpoints.fleet
  for signers: [ObjectSigner] in [
    [.identity(.rosterKey("worker-1"), fleet.worker)], [.identity(.rosterKey("console-1"), fleet.console)],
    [
      .identity(.rosterKey("laptop"), fleet.operatorKey),
      .presence(.rosterKey("laptop"), fleet.operatorPresence),
    ],
  ] {
    #expect(throws: RosterCheckpointRejection.signersNotAuthorized) {
      try checkpoints.verify(try checkpoints.signed(signers: signers))
    }
  }
  #expect(throws: RosterCheckpointRejection.object(.presenceSignerMismatch)) {
    try checkpoints.verify(
      try checkpoints.signed(signers: [
        .identity(.rosterKey("vault-1"), fleet.vaultNode),
        .presence(.rosterKey("console-1"), fleet.consolePresence),
      ]))
  }
  #expect(throws: RosterCheckpointRejection.object(.developmentSignerNotAccepted)) {
    try checkpoints.verify(
      try checkpoints.signed(signers: [.identity(.developmentKey, fleet.developmentKey)]))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDevelopmentCheckpointIsTheDevelopmentKeyAloneUnderDevelopmentTrust()
  throws
{
  let fleet = try RosterFixture()
  let roster = try fleet.developmentGenesis()
  let verifier = RosterCheckpointVerifier(
    fleetID: Fixture.fleet, trust: .insecureDevelopment(developmentKey: fleet.developmentKey.publicKey),
    clock: fleet.clock, replayStore: InMemoryReplayStore())
  func signed(_ signers: [ObjectSigner]) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .rosterCheckpoint,
      fleetID: Fixture.fleet, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: Fixture.now,
      expiresAt: Fixture.now + 600, epoch: 1, rosterVersion: 1, signer: signers[0].reference,
      audience: RosterVerifier.audience)
    return try SignedObject.sign(
      header: header, body: try JSONEncoder().encode(CheckpointBody(rosterHash: roster.contentHash)),
      signers: signers
    ).encoded
  }
  let checkpoint = try verifier.verify(
    try signed([.identity(.developmentKey, fleet.developmentKey)]), current: roster, highestEpochSeen: 1)
  #expect(checkpoint.acceptedUnderDevelopmentKey)
  #expect(throws: RosterCheckpointRejection.signersNotAuthorized) {
    try verifier.verify(
      try signed([.identity(.rosterKey("vault-1"), fleet.vaultNode)]), current: roster, highestEpochSeen: 1)
  }
  #expect(throws: RosterCheckpointRejection.trustModeMismatch) {
    try verifier.verify(
      try signed([.identity(.developmentKey, fleet.developmentKey)]), current: try fleet.productionGenesis(),
      highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckpointMustNameTheCurrentRoster() throws {
  let checkpoints = try Checkpoints()
  #expect(throws: RosterCheckpointRejection.rosterNotCurrent) {
    try checkpoints.verify(try checkpoints.signed(naming: checkpoints.first))
  }
  #expect(throws: RosterCheckpointRejection.object(.rosterStale)) {
    try checkpoints.verify(try checkpoints.signed(rosterVersion: 3))
  }
  #expect(throws: RosterCheckpointRejection.rosterMismatch) {
    try checkpoints.verify(
      try checkpoints.signed(
        body: JSONEncoder().encode(CheckpointBody(rosterHash: Data(repeating: 7, count: 32)))))
  }
  #expect(throws: RosterCheckpointRejection.rosterMismatch) {
    try checkpoints.verify(try checkpoints.signed(epoch: 2))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckpointLivesAtMostFifteenMinutes() throws {
  let checkpoints = try Checkpoints()
  _ = try checkpoints.verify(try checkpoints.signed(lifetime: 900))
  #expect(throws: RosterCheckpointRejection.object(.lifetimeTooLong)) {
    try checkpoints.verify(try checkpoints.signed(lifetime: 901))
  }
  #expect(throws: RosterCheckpointRejection.object(.expired)) {
    try checkpoints.verify(try checkpoints.signed(issuedAt: Fixture.now - 1100, lifetime: 900))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckpointBodyIsStrict() throws {
  let checkpoints = try Checkpoints()
  let hash = checkpoints.current.contentHash.base64EncodedString()
  #expect(throws: RosterCheckpointRejection.body(.unknownField)) {
    try checkpoints.verify(try checkpoints.signed(body: Data(#"{"roster_hash":"\#(hash)","note":1}"#.utf8)))
  }
  #expect(throws: RosterCheckpointRejection.invalidRosterHash) {
    try checkpoints.verify(
      try checkpoints.signed(
        body: Data(#"{"roster_hash":"\#(Data(repeating: 1, count: 31).base64EncodedString())"}"#.utf8)))
  }
}

// MARK: - Check, commit and reverify

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCheckedCheckpointIsCommittedOnlyByItsVerifier() throws {
  let checkpoints = try Checkpoints()
  let checked = try checkpoints.verifier.check(
    try checkpoints.signed(), current: checkpoints.current, highestEpochSeen: 1)
  #expect(checkpoints.store.count == 0)
  #expect(throws: RosterCheckpointRejection.object(.checkedByAnotherVerifier)) {
    try checkpoints.verifier.commit(checked) { _, _, _ in true }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStoredCheckpointReverifiesLongAfterItExpired() throws {
  let checkpoints = try Checkpoints()
  let verifier = checkpoints.verifier
  let encoded = try checkpoints.signed()
  let checked = try verifier.check(encoded, current: checkpoints.current, highestEpochSeen: 1)
  _ = try verifier.commit(checked) { _, _, _ in true }
  checkpoints.fleet.clock.set(TimeInterval(Fixture.now + 30 * 86_400))
  #expect(try verifier.reverify(encoded, current: checkpoints.current).issuedAt == Fixture.now)
  let parsed = try SignedObject(parsing: encoded)
  let tampered = flipping(encoded, at: 4 + parsed.encodedHeader.count + 32 + 4 + parsed.salt.count + 3)
  #expect(throws: RosterCheckpointRejection.object(.bodyDigestMismatch)) {
    try verifier.reverify(tampered, current: checkpoints.current)
  }
}

// MARK: - Which checkpoint a node keeps

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeKeepsTheNewestCheckpoint() throws {
  let checkpoints = try Checkpoints()
  let older = try checkpoints.verify(try checkpoints.signed(issuedAt: Fixture.now - 60))
  let newer = try checkpoints.verify(try checkpoints.signed())
  #expect(older.supersedes(nil))
  #expect(newer.supersedes(older))
  #expect(!older.supersedes(newer))
  #expect(!newer.supersedes(newer))
}

// MARK: - Staleness

@Test(.timeLimit(.minutes(1)), .diagRecorded) func stalenessIsMeasuredFromTheCheckpointWithInclusiveBounds() throws {
  let checkpoints = try Checkpoints()
  let checkpoint = try checkpoints.verify(try checkpoints.signed())
  let staleness = RosterStaleness(roster: checkpoints.current, checkpoint: checkpoint)
  let cases: [(Int64, Bool, Bool)] = [
    (-60, true, true), (0, true, true), (899, true, true), (900, true, true), (901, false, true),
    (86_399, false, true), (86_400, false, true), (86_401, false, false),
  ]
  for (age, secretBearing, other) in cases {
    #expect(staleness.permits(.secretBearing, at: Fixture.now + age) == secretBearing, "age \(age)")
    #expect(staleness.permits(.other, at: Fixture.now + age) == other, "age \(age)")
  }
  #expect(staleness.age(at: Fixture.now - 60) == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterIsStaleWithoutACheckpointNamingIt() throws {
  let checkpoints = try Checkpoints()
  let checkpoint = try checkpoints.verify(try checkpoints.signed())
  // Another roster at the checkpoint's version: a fork, which the checkpoint does not vouch for.
  var forked = try checkpoints.fleet.update(of: checkpoints.first)
  forked.minimumEngineVersion = "0.9.0"
  let fork = try checkpoints.fleet.productionVerifier().verify(
    try checkpoints.fleet.signedByVaultAndConsole(forked, rosterVersion: 1), current: checkpoints.first,
    highestEpochSeen: 1)
  #expect(fork.rosterVersion == checkpoint.rosterVersion)
  for staleness in [
    RosterStaleness(roster: checkpoints.current, checkpoint: nil),
    RosterStaleness(roster: checkpoints.first, checkpoint: checkpoint),
    RosterStaleness(roster: nil, checkpoint: checkpoint),
    RosterStaleness(roster: fork, checkpoint: checkpoint),
  ] {
    #expect(staleness.age(at: Fixture.now) == nil)
    #expect(!staleness.permits(.other, at: Fixture.now))
  }
}
