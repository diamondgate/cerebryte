import CerebryteProtocol
import Foundation
import Testing

// MARK: - Acceptance

@Test(.timeLimit(.minutes(1)), .diagRecorded) func validObjectIsAcceptedAndReportsItsSigners() throws {
  let harness = try VerifierHarness()
  let verified = try harness.verify(try harness.sign())
  #expect(verified.object.body == Fixture.body)
  #expect(verified.signedBy == [SignatureLabel(signer: .rosterKey("alice"), role: .identity)])
  #expect(!verified.acceptedUnderDevelopmentKey)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func presenceSignatureIsVerifiedAndReported() throws {
  let harness = try VerifierHarness()
  let header = try Fixture.header(presenceSigner: .rosterKey("alice"))
  let object = try SignedObject.sign(
    header: header, body: Fixture.body,
    signers: [
      .identity(.rosterKey("alice"), harness.alice), .presence(.rosterKey("alice"), harness.alicePresence),
    ])
  let verified = try harness.verify(object)
  #expect(verified.signedBy.map(\.role) == [.identity, .presence])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func presenceSignatureMustBeByTheHeaderSigner() throws {
  let harness = try VerifierHarness()
  let header = try Fixture.header(signer: .rosterKey("bob"), presenceSigner: .rosterKey("alice"))
  let object = try SignedObject.sign(
    header: header, body: Fixture.body,
    signers: [
      .identity(.rosterKey("bob"), harness.bob), .presence(.rosterKey("alice"), harness.alicePresence),
    ])
  #expect(throws: SignedObjectRejection.presenceSignerMismatch) { try harness.verify(object) }
}

// Only roster verification may accept another signer's presence key (the console's); the plain verifier
// refuses it whatever the object type.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func plainVerifierRefusesAnotherSignersPresenceEvenOnARoster() throws {
  let harness = try VerifierHarness()
  let header = try Fixture.header(
    signer: .rosterKey("bob"), presenceSigner: .rosterKey("alice"), type: "roster")
  let object = try SignedObject.sign(
    header: header, body: Fixture.body,
    signers: [
      .identity(.rosterKey("bob"), harness.bob), .presence(.rosterKey("alice"), harness.alicePresence),
    ])
  #expect(throws: SignedObjectRejection.presenceSignerMismatch) {
    try harness.verifier().verify(
      object.encoded, expecting: .roster, signers: harness.directory, highestEpochSeen: 1)
  }
}

// MARK: - Step 1: parse, floors, signatures

@Test(.timeLimit(.minutes(1)), .diagRecorded) func unknownSuiteIsRefused() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(try Fixture.header(suite: SignatureSuite(rawValue: 2)))
  #expect(throws: SignedObjectRejection.unknownSuite) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func suiteBelowTheRosterFloorIsRefused() throws {
  let harness = try VerifierHarness(policy: Fixture.policy(minimumSuite: SignatureSuite(rawValue: 2)))
  #expect(throws: SignedObjectRejection.suiteBelowFloor) { try harness.verify(try harness.sign()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func unexpectedObjectTypeIsRefused() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(try Fixture.header(type: "lease-request"))
  #expect(throws: SignedObjectRejection.unexpectedObjectType) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureUnderAnotherObjectTypeContextIsInvalid() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  let forged = try harness.alice.signature(
    for: signatureInput(of: object), context: context(for: "lease-request"))
  let tampered = reframe(
    object, signatures: [SignatureSlot(signer: .rosterKey("alice"), role: .identity, signature: forged)])
  #expect(throws: SignedObjectRejection.invalidSignature) { try harness.verify(tampered) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func tamperedHeaderBreaksTheSignature() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  // The last header byte is the audience's final character: "worker-1" becomes "worker-0".
  let tampered = flipping(object.encoded, at: 4 + object.encodedHeader.count - 1)
  #expect(try SignedObject(parsing: tampered).header.audience == "worker-0")
  harness.policyAudiences(["worker-0", "worker-1"])
  #expect(throws: SignedObjectRejection.invalidSignature) { try harness.verify(tampered) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func tamperedBodyDigestBreaksTheSignature() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  #expect(throws: SignedObjectRejection.invalidSignature) {
    try harness.verify(flipping(object.encoded, at: 4 + object.encodedHeader.count))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func tamperedBodyOrSaltFailsTheDigestCheck() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  let saltOffset = 4 + object.encodedHeader.count + 32 + 4
  #expect(throws: SignedObjectRejection.bodyDigestMismatch) {
    try harness.verify(flipping(object.encoded, at: saltOffset))
  }
  #expect(throws: SignedObjectRejection.bodyDigestMismatch) {
    try harness.verify(flipping(object.encoded, at: saltOffset + 32))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func tamperingEitherSignatureHalfIsInvalid() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  let signature = object.signatures[0].signature
  for offset in [0, signature.count - 1] {
    let slot = SignatureSlot(
      signer: .rosterKey("alice"), role: .identity, signature: flipping(signature, at: offset))
    #expect(throws: SignedObjectRejection.invalidSignature) {
      try harness.verify(reframe(object, signatures: [slot]))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureByAnotherKeyIsInvalid() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(key: try SoftwareCompositeSigningKey())
  #expect(throws: SignedObjectRejection.invalidSignature) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func unknownSignerIsRefused() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(try Fixture.header(signer: .rosterKey("mallory")))
  #expect(throws: SignedObjectRejection.unknownSigner) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func presenceSignatureWithoutAPresenceKeyIsAnUnknownSigner() throws {
  let harness = try VerifierHarness()
  let header = try Fixture.header(signer: .rosterKey("bob"), presenceSigner: .rosterKey("bob"))
  let object = try SignedObject.sign(
    header: header, body: Fixture.body,
    signers: [.identity(.rosterKey("bob"), harness.bob), .presence(.rosterKey("bob"), harness.alicePresence)])
  #expect(throws: SignedObjectRejection.unknownSigner) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func sessionCertificateSignersAreNotYetSupported() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(
    try Fixture.header(signer: .sessionCertificate(Data(repeating: 7, count: 32))))
  #expect(throws: SignedObjectRejection.unsupportedSignerReference) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func developmentKeyIsRefusedByARosterDirectory() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(try Fixture.header(signer: .developmentKey))
  #expect(throws: SignedObjectRejection.developmentSignerNotAccepted) { try harness.verify(object) }
}

// MARK: - Step 2: freshness

@Test(.timeLimit(.minutes(1)), .diagRecorded) func wrongFleetIsRefused() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(try Fixture.header(fleet: Fixture.otherFleet))
  #expect(throws: SignedObjectRejection.wrongFleet) { try harness.verify(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func wrongAudienceIsRefused() throws {
  let harness = try VerifierHarness()
  #expect(throws: SignedObjectRejection.wrongAudience) {
    try harness.verify(try harness.sign(try Fixture.header(audience: "worker-2")))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func epochOlderThanTheHighestSeenIsRefused() throws {
  let harness = try VerifierHarness()
  #expect(throws: SignedObjectRejection.staleEpoch) {
    try harness.verify(try harness.sign(try Fixture.header(epoch: 4)), highestEpochSeen: 5)
  }
  _ = try harness.verify(try harness.sign(try Fixture.header(epoch: 5)), highestEpochSeen: 5)
  _ = try harness.verify(try harness.sign(try Fixture.header(epoch: 6)), highestEpochSeen: 5)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func issuedAtToleranceIsExactly120Seconds() throws {
  let harness = try VerifierHarness()
  let now = Fixture.now
  _ = try harness.verify(try harness.sign(try Fixture.header(issuedAt: now + 120, expiresAt: now + 3600)))
  #expect(throws: SignedObjectRejection.notYetValid) {
    try harness.verify(try harness.sign(try Fixture.header(issuedAt: now + 121, expiresAt: now + 3600)))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func expiryToleranceIsExactly120Seconds() throws {
  let harness = try VerifierHarness()
  let now = Fixture.now
  _ = try harness.verify(try harness.sign(try Fixture.header(issuedAt: now - 3600, expiresAt: now - 120)))
  #expect(throws: SignedObjectRejection.expired) {
    try harness.verify(try harness.sign(try Fixture.header(issuedAt: now - 3600, expiresAt: now - 121)))
  }
}

// Boundaries compare whole seconds: a clock half a second past the boundary is still at it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func clockIsFlooredToWholeSecondsBeforeComparing() throws {
  let harness = try VerifierHarness()
  harness.clock.set(TimeInterval(Fixture.now) + 0.5)
  _ = try harness.verify(
    try harness.sign(try Fixture.header(issuedAt: Fixture.now - 3600, expiresAt: Fixture.now - 120)))
  harness.directory.entries[.rosterKey("alice")]?.expiresAt = Fixture.now
  _ = try harness.verify(try harness.sign())
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func lifetimeAboveTheDefaultMaximumOf24HoursIsRefused() throws {
  let harness = try VerifierHarness()
  #expect(VerifierPolicy.defaultMaximumLifetime == 86_400)
  _ = try harness.verify(try harness.sign(try Fixture.header(expiresAt: Fixture.now + 86_400)))
  #expect(throws: SignedObjectRejection.lifetimeTooLong) {
    try harness.verify(try harness.sign(try Fixture.header(expiresAt: Fixture.now + 86_401)))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func lifetimeMaximumIsSetPerObjectType() throws {
  var policy = Fixture.policy()
  policy.maximumLifetimes[try ObjectType(Fixture.objectType)] = 900
  let harness = try VerifierHarness(policy: policy)
  _ = try harness.verify(try harness.sign(try Fixture.header(expiresAt: Fixture.now + 900)))
  #expect(throws: SignedObjectRejection.lifetimeTooLong) {
    try harness.verify(try harness.sign(try Fixture.header(expiresAt: Fixture.now + 901)))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func extremeTimestampsAreRefusedWithoutOverflow() throws {
  let harness = try VerifierHarness()
  #expect(throws: SignedObjectRejection.lifetimeTooLong) {
    try harness.verify(try harness.sign(try Fixture.header(issuedAt: .min, expiresAt: .max)))
  }
  var policy = Fixture.policy()
  policy.maximumLifetimes[try ObjectType(Fixture.objectType)] = .max
  let unbounded = try VerifierHarness(policy: policy)
  #expect(throws: SignedObjectRejection.notYetValid) {
    try unbounded.verify(try unbounded.sign(try Fixture.header(issuedAt: .max - 1, expiresAt: .max)))
  }
  #expect(throws: SignedObjectRejection.expired) {
    try unbounded.verify(try unbounded.sign(try Fixture.header(issuedAt: .min, expiresAt: .min + 1)))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func replayedObjectIsRefused() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  _ = try harness.verify(object)
  #expect(throws: SignedObjectRejection.replayed) { try harness.verify(object) }
}

// `now` is floored, so an object passes freshness through the whole of second expiry + 120. Its replay record must
// be held as long, and is let go only once the object can no longer pass (cerebryte#21).
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: ReplayStoreKind.allCases)
func anObjectIsAReplayThroughTheLastSecondItCanPassFreshness(store kind: ReplayStoreKind) throws {
  let store = try kind.make()
  let harness = try VerifierHarness(replayStore: store)
  let object = try harness.sign()
  _ = try harness.verify(object)
  let key = ReplayKey(signer: object.header.signer, uniqueID: object.header.uniqueID)
  let lastFreshSecond = TimeInterval(object.header.expiresAt + SignedObjectVerifier.clockTolerance)
  for offset in [0, 0.5, 0.999] {
    harness.clock.set(lastFreshSecond + offset)
    #expect(throws: SignedObjectRejection.replayed) { try harness.verify(object) }
    #expect(try store.contains(key, at: harness.clock.now()))
  }
  harness.clock.set(lastFreshSecond + 1)
  #expect(throws: SignedObjectRejection.expired) { try harness.verify(object) }
  #expect(try !store.contains(key, at: harness.clock.now()))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: ReplayStoreKind.allCases)
func aCopyCheckedBeforeTheFirstWasRecordedIsAReplayAtCommitThroughTheLastFreshSecond(
  store kind: ReplayStoreKind
) throws {
  let harness = try VerifierHarness(replayStore: try kind.make())
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  let object = try harness.sign()
  let first = try verifier.check(
    object.encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  let second = try verifier.check(
    object.encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  _ = try verifier.commit(first)
  harness.clock.set(TimeInterval(object.header.expiresAt + SignedObjectVerifier.clockTolerance) + 0.999)
  #expect(throws: SignedObjectRejection.replayed) { try verifier.commit(second) }
}

// A record pruned once its object lapsed must not reopen when the wall clock steps back within the tolerance.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: ReplayStoreKind.allCases)
func aClockSteppedBackAfterAPruneStillFindsTheObjectReplayed(store kind: ReplayStoreKind) throws {
  let harness = try VerifierHarness(replayStore: try kind.make())
  let object = try harness.sign()
  _ = try harness.verify(object)
  let lastFreshSecond = TimeInterval(object.header.expiresAt + SignedObjectVerifier.clockTolerance)
  harness.clock.set(lastFreshSecond + 1.2)
  _ = try harness.verify(
    try harness.sign(try Fixture.header(issuedAt: Fixture.now + 3600, expiresAt: Fixture.now + 7200)))
  harness.clock.set(lastFreshSecond + 0.8)
  #expect(throws: SignedObjectRejection.replayed) { try harness.verify(object) }
}

// docs/protocol.md design note: a mirrored ECDSA half verifies, but carries the same unique id.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func mirroredSignatureVerifiesButIsRejectedAsAReplay() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  let slot = object.signatures[0]
  let mirrored = reframe(
    object,
    signatures: [
      SignatureSlot(
        signer: slot.signer, role: slot.role,
        signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
    ])
  #expect(mirrored != object.encoded)
  try harness.alice.publicKey.verify(
    try SignedObject(parsing: mirrored).signatures[0].signature, for: signatureInput(of: object),
    context: context(for: Fixture.objectType))
  _ = try harness.verify(object)
  #expect(throws: SignedObjectRejection.replayed) { try harness.verify(mirrored) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func recombinedSignatureHalvesAreRejectedAsAReplay() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign()
  let second = try harness.alice.signature(
    for: signatureInput(of: object), context: context(for: Fixture.objectType))
  let recombined = mldsaHalf(of: object.signatures[0].signature) + ecdsaHalf(of: second)
  _ = try harness.verify(object)
  #expect(throws: SignedObjectRejection.replayed) {
    try harness.verify(
      reframe(
        object,
        signatures: [SignatureSlot(signer: .rosterKey("alice"), role: .identity, signature: recombined)]))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func sameUniqueIDWithDifferentContentIsAReplay() throws {
  let harness = try VerifierHarness()
  let header = try Fixture.header()
  let first = try SignedObject.sign(
    header: header, body: Fixture.body, signers: [.identity(.rosterKey("alice"), harness.alice)])
  let second = try SignedObject.sign(
    header: header, body: Data(#"{"job":"deploy","class":"ci"}"#.utf8),
    signers: [.identity(.rosterKey("alice"), harness.alice)])
  #expect(first.contentHash != second.contentHash)
  _ = try harness.verify(first)
  #expect(throws: SignedObjectRejection.replayed) { try harness.verify(second) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func replayKeyIsPerSigner() throws {
  let harness = try VerifierHarness()
  let header = try Fixture.header()
  var bobHeader = header
  bobHeader.signer = .rosterKey("bob")
  _ = try harness.verify(try harness.sign(header))
  _ = try harness.verify(try harness.sign(bobHeader, key: harness.bob))
}

// Two copies verified concurrently both pass the step 2 lookup; the atomic insert must refuse the second.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func losingTheReplayInsertRaceIsAReplay() throws {
  let harness = try VerifierHarness(replayStore: RacingReplayStore())
  #expect(throws: SignedObjectRejection.replayed) { try harness.verify(try harness.sign()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func checkRecordsNothingAndCommitRecordsOnce() throws {
  let harness = try VerifierHarness()
  let encoded = try harness.sign().encoded
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  _ = try verifier.check(encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  let checked = try verifier.check(encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  _ = try verifier.commit(checked)
  #expect(throws: SignedObjectRejection.replayed) { try verifier.commit(checked) }
  #expect(throws: SignedObjectRejection.replayed) {
    try verifier.check(encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func commitThroughAnotherVerifierIsRefused() throws {
  let store = InMemoryReplayStore()
  let harness = try VerifierHarness(replayStore: store)
  let checked = try harness.verifier().check(
    try harness.sign().encoded, expecting: try ObjectType(Fixture.objectType), signers: harness.directory,
    highestEpochSeen: 1)
  #expect(throws: SignedObjectRejection.checkedByAnotherVerifier) { try harness.verifier().commit(checked) }
  #expect(store.count == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func commitCanRecordThroughTheCallersOwnInsert() throws {
  let store = InMemoryReplayStore()
  let harness = try VerifierHarness(replayStore: store)
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  let checked = try verifier.check(
    try harness.sign().encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  var recorded: [ReplayKey] = []
  _ = try verifier.commit(checked) { key, _, _ in
    recorded.append(key)
    return true
  }
  #expect(recorded.count == 1)
  // The verifier's own store was not used; the caller's insert decides.
  #expect(store.count == 0)
  #expect(throws: SignedObjectRejection.replayed) { try verifier.commit(checked) { _, _, _ in false } }
  struct Unavailable: Error {}
  #expect(throws: SignedObjectRejection.replayStoreUnavailable) {
    try verifier.commit(checked) { _, _, _ in throw Unavailable() }
  }
  #expect(throws: SignedObjectRejection.checkedByAnotherVerifier) {
    try harness.verifier().commit(checked) { _, _, _ in true }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func commitRechecksExpiryAgainstTheClock() throws {
  let store = InMemoryReplayStore()
  let harness = try VerifierHarness(replayStore: store)
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  let expiresAt = Fixture.now + 3600
  let late = try verifier.check(
    try harness.sign().encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  let onTime = try verifier.check(
    try harness.sign().encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  harness.clock.set(TimeInterval(expiresAt + 121))
  #expect(throws: SignedObjectRejection.expired) { try verifier.commit(late) }
  #expect(store.count == 0)
  harness.clock.set(TimeInterval(expiresAt + 120))
  _ = try verifier.commit(onTime)
  #expect(store.count == 1)
}

/// A caller that acts on a repeat only after further steps confirms it as a first copy is committed: through the
/// verifier that checked it, and still within its own and its signers' expiry. Nothing is recorded.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRepeatIsConfirmedAsACommitIsMade() throws {
  let store = InMemoryReplayStore()
  let harness = try VerifierHarness(replayStore: store)
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  let encoded = try harness.sign().encoded
  _ = try verifier.verify(encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  let repeated = try verifier.checkRepeat(
    encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  try verifier.confirm(repeated)
  #expect(store.count == 1)
  #expect(throws: SignedObjectRejection.checkedByAnotherVerifier) { try harness.verifier().confirm(repeated) }
  harness.clock.set(TimeInterval(Fixture.now + 3600 + 120))
  try verifier.confirm(repeated)
  harness.clock.set(TimeInterval(Fixture.now + 3600 + 121))
  #expect(throws: SignedObjectRejection.expired) { try verifier.confirm(repeated) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRepeatIsConfirmedOnlyWhileItsSignersHaveNotExpired() throws {
  let harness = try VerifierHarness()
  harness.directory.entries[.rosterKey("alice")]?.expiresAt = Fixture.now + 10
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  let encoded = try harness.sign().encoded
  _ = try verifier.verify(encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  let repeated = try verifier.checkRepeat(
    encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  harness.clock.set(TimeInterval(Fixture.now + 10))
  try verifier.confirm(repeated)
  harness.clock.set(TimeInterval(Fixture.now + 11))
  #expect(throws: SignedObjectRejection.signerExpired) { try verifier.confirm(repeated) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func commitRechecksTheSignersExpiryAgainstTheClock() throws {
  let store = InMemoryReplayStore()
  let harness = try VerifierHarness(replayStore: store)
  harness.directory.entries[.rosterKey("alice")]?.expiresAt = Fixture.now + 10
  let verifier = harness.verifier()
  let type = try ObjectType(Fixture.objectType)
  let late = try verifier.check(
    try harness.sign().encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  let onTime = try verifier.check(
    try harness.sign().encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
  harness.clock.set(TimeInterval(Fixture.now + 11))
  #expect(throws: SignedObjectRejection.signerExpired) { try verifier.commit(late) }
  #expect(store.count == 0)
  harness.clock.set(TimeInterval(Fixture.now + 10))
  _ = try verifier.commit(onTime)
  #expect(store.count == 1)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func objectsVerifiedAgainstADevelopmentDirectoryAreMarked() throws {
  let harness = try VerifierHarness()
  harness.directory.acceptedUnderDevelopmentKey = true
  #expect(try harness.verify(try harness.sign()).acceptedUnderDevelopmentKey)
}

/// A caller that acts before committing, or on a repeat, logs the mark from what it checked.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func checkedAndRepeatedObjectsCarryTheMark() throws {
  for development in [false, true] {
    let harness = try VerifierHarness()
    harness.directory.acceptedUnderDevelopmentKey = development
    let verifier = harness.verifier()
    let object = try harness.sign()
    let type = try ObjectType(Fixture.objectType)
    let checked = try verifier.check(
      object.encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
    #expect(checked.acceptedUnderDevelopmentKey == development)
    _ = try verifier.commit(checked)
    let repeated = try verifier.checkRepeat(
      object.encoded, expecting: type, signers: harness.directory, highestEpochSeen: 1)
    #expect(repeated.acceptedUnderDevelopmentKey == development)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func objectsSignedByTheDevelopmentKeyAreMarked() throws {
  let harness = try VerifierHarness()
  let developmentKey = try SoftwareCompositeSigningKey()
  harness.directory.entries[.developmentKey] = DirectoryEntry(
    identityKey: developmentKey.publicKey, presenceKey: nil, isActive: true, expiresAt: nil)
  let verified = try harness.verify(
    try harness.sign(try Fixture.header(signer: .developmentKey), key: developmentKey))
  #expect(verified.acceptedUnderDevelopmentKey)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func replayStoreFailureFailsClosed() throws {
  let harness = try VerifierHarness(replayStore: FailingReplayStore())
  #expect(throws: SignedObjectRejection.replayStoreUnavailable) { try harness.verify(try harness.sign()) }
}

// MARK: - Step 3: roster

@Test(.timeLimit(.minutes(1)), .diagRecorded) func objectNamingANewerRosterIsReportedAsRosterStale() throws {
  let harness = try VerifierHarness()
  let known = try harness.sign(try Fixture.header(rosterVersion: 2))
  let unknown = try harness.sign(try Fixture.header(signer: .rosterKey("carol"), rosterVersion: 2))
  #expect(throws: SignedObjectRejection.rosterStale) { try harness.verify(known) }
  #expect(throws: SignedObjectRejection.rosterStale) { try harness.verify(unknown) }
}

// A rejected object must stay acceptable once the verifier catches up, so nothing is recorded early.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func rosterStaleObjectIsAcceptedAfterTheRosterCatchesUp() throws {
  let harness = try VerifierHarness()
  let object = try harness.sign(try Fixture.header(rosterVersion: 2))
  #expect(throws: SignedObjectRejection.rosterStale) { try harness.verify(object) }
  harness.directory.rosterVersion = 2
  _ = try harness.verify(object)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func suspendedOrRevokedSignerIsRefused() throws {
  let harness = try VerifierHarness()
  harness.directory.entries[.rosterKey("alice")]?.isActive = false
  #expect(throws: SignedObjectRejection.signerNotActive) { try harness.verify(try harness.sign()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func expiredSignerIsRefused() throws {
  let harness = try VerifierHarness()
  harness.directory.entries[.rosterKey("alice")]?.expiresAt = Fixture.now
  _ = try harness.verify(try harness.sign())
  harness.directory.entries[.rosterKey("alice")]?.expiresAt = Fixture.now - 1
  #expect(throws: SignedObjectRejection.signerExpired) { try harness.verify(try harness.sign()) }
}

// MARK: - Helpers

final class VerifierHarness {
  let alice: SoftwareCompositeSigningKey
  let alicePresence: SoftwareCompositeSigningKey
  let bob: SoftwareCompositeSigningKey
  let clock = ManualClock(Fixture.now)
  let replayStore: any ReplayStore
  var policy: VerifierPolicy
  var directory: TestDirectory

  init(policy: VerifierPolicy = Fixture.policy(), replayStore: any ReplayStore = InMemoryReplayStore()) throws
  {
    alice = try SoftwareCompositeSigningKey()
    alicePresence = try SoftwareCompositeSigningKey()
    bob = try SoftwareCompositeSigningKey()
    self.policy = policy
    self.replayStore = replayStore
    directory = TestDirectory(
      rosterVersion: 1,
      entries: [
        .rosterKey("alice"): DirectoryEntry(
          identityKey: alice.publicKey, presenceKey: alicePresence.publicKey, isActive: true, expiresAt: nil),
        .rosterKey("bob"): DirectoryEntry(
          identityKey: bob.publicKey, presenceKey: nil, isActive: true, expiresAt: nil),
      ])
  }

  func policyAudiences(_ audiences: Set<String>) { policy.audiences = audiences }

  func sign(_ header: SignedObjectHeader? = nil, key: SoftwareCompositeSigningKey? = nil) throws
    -> SignedObject
  {
    let header = try header ?? Fixture.header()
    return try SignedObject.sign(
      header: header, body: Fixture.body, signers: [.identity(header.signer, key ?? alice)])
  }

  func verify(_ object: SignedObject, highestEpochSeen: UInt64 = 1) throws -> VerifiedObject {
    try verify(object.encoded, highestEpochSeen: highestEpochSeen)
  }

  func verifier() -> SignedObjectVerifier {
    SignedObjectVerifier(policy: policy, clock: clock, replayStore: replayStore)
  }

  func verify(_ encoded: Data, highestEpochSeen: UInt64 = 1) throws -> VerifiedObject {
    try verifier().verify(
      encoded, expecting: try ObjectType(Fixture.objectType), signers: directory,
      highestEpochSeen: highestEpochSeen)
  }
}

/// The replay stores a verifier is used with.
enum ReplayStoreKind: String, CaseIterable, CustomTestStringConvertible {
  case memory, sqlite

  var testDescription: String { rawValue }

  func make() throws -> any ReplayStore {
    switch self {
    case .memory: return InMemoryReplayStore()
    case .sqlite: return try makeSQLiteReplayStore()
    }
  }
}

/// Reports nothing held, then finds the key already inserted: another verifier got there first.
struct RacingReplayStore: ReplayStore {
  func contains(_ key: ReplayKey, at now: Date) -> Bool { false }
  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) -> Bool { false }
}

struct FailingReplayStore: ReplayStore {
  struct Unavailable: Error {}
  func contains(_ key: ReplayKey, at now: Date) throws -> Bool { throw Unavailable() }
  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool { throw Unavailable() }
}
