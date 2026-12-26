import CerebryteProtocol
import Foundation
import Testing

/// A production fleet at roster version 2 with a relay and the laptop marked, and an admission verifier that keeps
/// its replay store.
private struct Admissions {
  static let relayID = "9a8b7c6d5e4f30211203f4e5d6c7b8a9"

  let fleet: RosterFixture
  let current: VerifiedRoster
  let store = InMemoryReplayStore()
  let verifier: RelayAdmissionVerifier

  init() throws {
    fleet = try RosterFixture()
    let first = try fleet.productionGenesis()
    var next = try fleet.update(of: first)
    next.relay = RosterRelay(id: Self.relayID, origins: ["https://relay.example.com"])
    next.identities[3].relay = [.client]
    current = try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(next, rosterVersion: 1), current: first, highestEpochSeen: 1)
    verifier = RelayAdmissionVerifier(
      fleetID: Fixture.fleet, trust: .production(genesisAnchor: fleet.anchor()), clock: fleet.clock,
      replayStore: store)
  }

  func signed(issuedAt: Int64 = Fixture.now, lifetime: Int64 = 3600, body: Data? = nil) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .relayAdmission,
      fleetID: Fixture.fleet, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt,
      expiresAt: issuedAt + lifetime, epoch: 1, rosterVersion: 2, signer: .rosterKey("vault-1"),
      audience: RelayAdmission.audience(relayID: Self.relayID))
    let body = try body ?? JSONEncoder().encode(RelayAdmission.projection(of: current.document, at: issuedAt))
    return try SignedObject.sign(
      header: header, body: body, signers: [.identity(.rosterKey("vault-1"), fleet.vaultNode)]
    ).encoded
  }

  func verify(_ encoded: Data, held: VerifiedRelayAdmission? = nil) throws -> VerifiedRelayAdmission {
    try verifier.commit(try verifier.check(encoded, current: current, highestEpochSeen: 1, held: held))
  }
}

@Test(.timeLimit(.minutes(1))) func anAdmissionListsTheMarkedIdentitiesAsTheirBareKeys() throws {
  let admissions = try Admissions()
  let encoded = try admissions.signed()
  let admission = try admissions.verify(encoded)
  let laptop = try #require(admissions.current.document.identities.first { $0.id == "laptop" })
  #expect(
    admission.identities == [
      RelayAdmission.Entry(id: "laptop", identityKey: laptop.identityKey.publicKey, uses: [.client])
    ])
  #expect(admission.rosterVersion == 2)
  #expect(admission.issuedAt == Fixture.now)
  #expect(admission.encoded == encoded)
  #expect(!admission.acceptedUnderDevelopmentKey)
  let body = try #require(
    try JSONSerialization.jsonObject(with: try SignedObject(parsing: encoded).body)
      as? [String: [[String: Any]]])
  #expect(Set(body.keys) == ["identities"])
  #expect(Set(try #require(body["identities"]?.first).keys) == ["id", "identity_key", "uses"])
  #expect(
    body["identities"]?.first?["identity_key"] as? String
      == laptop.identityKey.publicKey.base64EncodedString())
}

@Test(.timeLimit(.minutes(1))) func admissionsAreOrderedByRosterVersionThenIssuedAt() throws {
  let admissions = try Admissions()
  let earlier = try admissions.verify(try admissions.signed(issuedAt: Fixture.now - 60))
  let later = try admissions.verify(try admissions.signed(), held: earlier)
  let other = try admissions.verifier.check(
    try admissions.signed(lifetime: 600), current: admissions.current, highestEpochSeen: 1, held: nil)
  let sibling = try admissions.verifier.commit(other)
  #expect(earlier.order(againstHeld: nil) == .newer)
  #expect(later.order(againstHeld: earlier) == .newer)
  #expect(earlier.order(againstHeld: later) == .older)
  #expect(later.order(againstHeld: later) == .repeat)
  #expect(sibling.order(againstHeld: later) == .conflict)
}

@Test(.timeLimit(.minutes(1))) func theHeldRecordDecidesStaleAndConflictingRecords() throws {
  let admissions = try Admissions()
  let held = try admissions.verify(try admissions.signed())
  #expect(throws: RelayAdmissionRejection.staleAdmission) {
    try admissions.verify(try admissions.signed(issuedAt: Fixture.now - 1), held: held)
  }
  #expect(throws: RelayAdmissionRejection.admissionConflict) {
    try admissions.verify(try admissions.signed(lifetime: 600), held: held)
  }
  // The held content under a unique id no replay store holds: refused as the copy it is.
  let unrecorded = RelayAdmissionVerifier(
    fleetID: Fixture.fleet, trust: .production(genesisAnchor: nil), clock: admissions.fleet.clock,
    replayStore: InMemoryReplayStore())
  #expect(throws: RelayAdmissionRejection.object(.replayed)) {
    try unrecorded.check(held.encoded, current: admissions.current, highestEpochSeen: 1, held: held)
  }
}

@Test(.timeLimit(.minutes(1))) func aRepeatIsTheHeldRecordAndARecordedCopyNoLongerHeldStaysReplayed() throws {
  let admissions = try Admissions()
  let encoded = try admissions.signed()
  let held = try admissions.verify(encoded)
  #expect(throws: RelayAdmissionRejection.object(.replayed)) {
    try admissions.verifier.check(encoded, current: admissions.current, highestEpochSeen: 1, held: held)
  }
  let repeated = try admissions.verifier.checkRepeat(
    encoded, current: admissions.current, highestEpochSeen: 1, held: held)
  #expect(repeated.contentHash == held.contentHash)
  #expect(throws: RelayAdmissionRejection.object(.replayed)) {
    try admissions.verifier.checkRepeat(encoded, current: admissions.current, highestEpochSeen: 1, held: nil)
  }
  #expect(throws: RelayAdmissionRejection.object(.notRecorded)) {
    try admissions.verifier.checkRepeat(
      try admissions.signed(), current: admissions.current, highestEpochSeen: 1, held: held)
  }
}

@Test(.timeLimit(.minutes(1))) func aBodyHoldsAtMost256Identities() throws {
  let admissions = try Admissions()
  let key = try #require(admissions.current.document.identities.first?.identityKey.publicKey)
  func listing(_ count: Int) throws -> Data {
    let identities = (0..<count).map {
      RelayAdmission.Entry(id: String(format: "id-%03d", $0), identityKey: key, uses: [.client])
    }
    return try admissions.signed(body: JSONEncoder().encode(RelayAdmission.Body(identities: identities)))
  }
  // 256 entries pass every body check, and are not the roster's projection.
  #expect(throws: RelayAdmissionRejection.admissionMismatch) { try admissions.verify(try listing(256)) }
  #expect(throws: RelayAdmissionRejection.tooManyIdentities) { try admissions.verify(try listing(257)) }
}

// MARK: - Check, commit and reverify

@Test(.timeLimit(.minutes(1))) func aCheckedAdmissionIsCommittedOnlyByItsVerifier() throws {
  let admissions = try Admissions()
  let checked = try admissions.verifier.check(
    try admissions.signed(), current: admissions.current, highestEpochSeen: 1, held: nil)
  #expect(admissions.store.count == 0)
  let other = RelayAdmissionVerifier(
    fleetID: Fixture.fleet, trust: .production(genesisAnchor: nil), clock: admissions.fleet.clock,
    replayStore: admissions.store)
  #expect(throws: RelayAdmissionRejection.object(.checkedByAnotherVerifier)) {
    try other.commit(checked) { _, _, _ in true }
  }
  var recorded: [ReplayKey] = []
  _ = try admissions.verifier.commit(checked) { key, _, _ in
    recorded.append(key)
    return true
  }
  #expect(recorded == [ReplayKey(signer: .rosterKey("vault-1"), uniqueID: checked.object.header.uniqueID)])
}

@Test(.timeLimit(.minutes(1))) func aStoredAdmissionReverifiesLongAfterItExpired() throws {
  let admissions = try Admissions()
  let encoded = try admissions.signed()
  _ = try admissions.verify(encoded)
  admissions.fleet.clock.set(TimeInterval(Fixture.now + 30 * 86_400))
  #expect(try admissions.verifier.reverify(encoded, current: admissions.current).issuedAt == Fixture.now)
  let parsed = try SignedObject(parsing: encoded)
  let tampered = flipping(encoded, at: 4 + parsed.encodedHeader.count + 32 + 4 + parsed.salt.count + 3)
  #expect(throws: RelayAdmissionRejection.object(.bodyDigestMismatch)) {
    try admissions.verifier.reverify(tampered, current: admissions.current)
  }
}

// MARK: - Alerts

@Test(.timeLimit(.minutes(1))) func aCopyOfAGenuineRecordRaisesNoAlert() {
  let copies: [RelayAdmissionRejection] = [
    .object(.replayed), .object(.expired), .object(.staleEpoch), .rosterNotCurrent, .staleAdmission,
  ]
  for rejection in copies { #expect(!rejection.raisesAlert, "\(rejection.reason)") }
  let beforeSignatures: [RelayAdmissionRejection] = [
    .trustModeMismatch, .noRelay, .object(.invalidSignature), .object(.unknownSigner), .object(.malformed),
  ]
  for rejection in beforeSignatures { #expect(!rejection.raisesAlert, "\(rejection.reason)") }
  let keyHolders: [RelayAdmissionRejection] = [
    .admissionMismatch, .admissionConflict, .rosterMismatch, .signersNotAuthorized, .bodyTooLarge,
    .object(.rosterStale), .object(.wrongAudience), .object(.notYetValid),
  ]
  for rejection in keyHolders { #expect(rejection.raisesAlert, "\(rejection.reason)") }
}
