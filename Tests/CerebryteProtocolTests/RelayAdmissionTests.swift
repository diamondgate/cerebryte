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

  /// A record of `roster` (the current one by default), by vault-1 unless `signer` says otherwise.
  func signed(
    issuedAt: Int64 = Fixture.now, lifetime: Int64 = 3600, epoch: UInt64 = 1, body: Data? = nil,
    of roster: VerifiedRoster? = nil, signer: (id: String, key: SoftwareCompositeSigningKey)? = nil
  ) throws -> Data {
    let roster = roster ?? current
    let signer = signer ?? ("vault-1", fleet.vaultNode)
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .relayAdmission,
      fleetID: Fixture.fleet, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt,
      expiresAt: issuedAt + lifetime, epoch: epoch, rosterVersion: roster.rosterVersion,
      signer: .rosterKey(signer.id),
      audience: RelayAdmission.audience(relayID: roster.document.relay?.id ?? Self.relayID))
    let body = try body ?? JSONEncoder().encode(RelayAdmission.projection(of: roster.document, at: issuedAt))
    return try SignedObject.sign(
      header: header, body: body, signers: [.identity(.rosterKey(signer.id), signer.key)]
    ).encoded
  }

  func verify(
    _ encoded: Data, held: VerifiedRelayAdmission? = nil, against roster: VerifiedRoster? = nil
  ) throws -> VerifiedRelayAdmission {
    try verifier.commit(
      try verifier.check(encoded, current: roster ?? current, highestEpochSeen: 1, held: held))
  }

  /// The roster after `roster` (the current one by default) with `change` made.
  func next(
    after roster: VerifiedRoster? = nil, _ change: (inout RosterDocument) throws -> Void = { _ in }
  ) throws -> VerifiedRoster {
    let roster = roster ?? current
    var document = try fleet.update(of: roster)
    try change(&document)
    return try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(document, rosterVersion: roster.rosterVersion), current: roster,
      highestEpochSeen: 1)
  }

  /// The refusal of `encoded` as a first copy against `roster`, and whether it raises an alert.
  func refusal(
    _ encoded: Data, against roster: VerifiedRoster? = nil, highestEpochSeen: UInt64 = 1
  ) -> (RelayAdmissionRejection?, Bool) {
    let roster = roster ?? current
    do {
      _ = try verifier.check(encoded, current: roster, highestEpochSeen: highestEpochSeen, held: nil)
      return (nil, false)
    } catch {
      return (error, verifier.raisesAlert(error, of: encoded, current: roster))
    }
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
  // The roster version comes first: a record of a newer roster issued earlier is still newer.
  let third = try admissions.next()
  let newerRoster = try admissions.verify(
    try admissions.signed(issuedAt: Fixture.now - 600, of: third), against: third)
  #expect(newerRoster.order(againstHeld: later) == .newer)
  #expect(later.order(againstHeld: newerRoster) == .older)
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

/// `serve` is never admitted: the projection drops it from a mark, and leaves out an identity marked `serve` alone.
@Test(.timeLimit(.minutes(1))) func theProjectionLeavesServeOut() throws {
  let admissions = try Admissions()
  let roster = try admissions.next { document in
    document.identities[2].relay = [.route, .push, .serve]
    document.identities[3].relay = nil
  }
  let worker = try #require(roster.document.identities.first { $0.id == "worker-1" })
  #expect(
    RelayAdmission.projection(of: roster.document, at: Fixture.now).identities == [
      RelayAdmission.Entry(id: "worker-1", identityKey: worker.identityKey.publicKey, uses: [.route, .push])
    ])
  let serveOnly = try admissions.next(after: roster) { $0.identities[2].relay = [.serve] }
  #expect(RelayAdmission.projection(of: serveOnly.document, at: Fixture.now).identities.isEmpty)
  #expect(try admissions.verify(try admissions.signed(of: serveOnly), against: serveOnly).identities.isEmpty)
}

/// An entry listing `serve` is refused for its uses, whatever the roster marks.
@Test(.timeLimit(.minutes(1))) func anEntryListingServeIsRefused() throws {
  let admissions = try Admissions()
  let roster = try admissions.next { $0.identities[2].relay = [.route, .serve] }
  let worker = try #require(roster.document.identities.first { $0.id == "worker-1" })
  for uses in [[RelayUse.serve], [.route, .serve]] {
    let body = try JSONEncoder().encode(
      RelayAdmission.Body(identities: [
        RelayAdmission.Entry(id: "worker-1", identityKey: worker.identityKey.publicKey, uses: uses)
      ]))
    let (rejection, alert) = admissions.refusal(
      try admissions.signed(body: body, of: roster), against: roster, highestEpochSeen: 1)
    #expect(rejection == .invalidRelayUse, "\(uses)")
    #expect(alert)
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

@Test(.timeLimit(.minutes(1))) func aCopyOfAGenuineRecordRaisesNoAlert() throws {
  let admissions = try Admissions()
  let laptop = ("laptop", admissions.fleet.operatorKey)
  let genuine = try admissions.signed()
  // Copies: expired, of an epoch below one seen since, or of a roster since replaced.
  #expect(
    admissions.refusal(try admissions.signed(issuedAt: Fixture.now - 7200)) == (.object(.expired), false))
  #expect(admissions.refusal(genuine, highestEpochSeen: 2) == (.object(.staleEpoch), false))
  #expect(admissions.refusal(genuine, against: try admissions.next()) == (.rosterNotCurrent, false))
  // Not copies: signed by an identity that signs no record, or naming an epoch its roster does not have.
  #expect(
    admissions.refusal(try admissions.signed(issuedAt: Fixture.now - 7200, signer: laptop))
      == (.object(.expired), true))
  #expect(admissions.refusal(try admissions.signed(epoch: 0)) == (.object(.staleEpoch), true))
  #expect(admissions.refusal(try admissions.signed(signer: laptop)) == (.signersNotAuthorized, true))
  #expect(
    admissions.refusal(try admissions.signed(body: Data(#"{"identities":[]}"#.utf8))) == (
      .admissionMismatch, true
    ))
  // Before the signatures verified, anyone could have sent it.
  let forged = flipping(genuine, at: genuine.count - 1)
  #expect(admissions.refusal(forged) == (.object(.invalidSignature), false))
}

/// A copy of a record recorded once is answered as a repeat while held; asked as a repeat when it was never recorded,
/// the replay store's answer is not the sender's doing.
@Test(.timeLimit(.minutes(1))) func aRepeatNeverRecordedRaisesNoAlert() throws {
  let admissions = try Admissions()
  let encoded = try admissions.signed()
  #expect(throws: RelayAdmissionRejection.object(.notRecorded)) {
    try admissions.verifier.checkRepeat(encoded, current: admissions.current, highestEpochSeen: 1, held: nil)
  }
  #expect(!admissions.verifier.raisesAlert(.object(.notRecorded), of: encoded, current: admissions.current))
}

/// A record held under one roster, sent again once the holder adopted a roster that changed the relay id, is a copy
/// of a record of an older roster, as a first copy and as a repeat.
@Test(.timeLimit(.minutes(1))) func aHeldRecordSentAgainAfterTheRelayIDChangedIsACopy() throws {
  let admissions = try Admissions()
  let encoded = try admissions.signed()
  let held = try admissions.verify(encoded)
  let third = try admissions.next { $0.relay?.id = "0123456789abcdef0123456789abcdef" }
  #expect(admissions.refusal(encoded, against: third) == (.rosterNotCurrent, false))
  #expect(throws: RelayAdmissionRejection.rosterNotCurrent) {
    try admissions.verifier.checkRepeat(encoded, current: third, highestEpochSeen: 1, held: held)
  }
  #expect(!admissions.verifier.raisesAlert(.rosterNotCurrent, of: encoded, current: third))
  // And a record of the new roster, to a holder still on the old one, is for a roster it does not hold yet.
  let newer = try admissions.signed(of: third)
  #expect(admissions.refusal(newer) == (.object(.rosterStale), true))
}

/// A recorded copy of a record by a vault node that a later roster suspended goes through the repeat path as a copy
/// of an older roster's record, not as its signer's standing.
@Test(.timeLimit(.minutes(1))) func aRecordedCopyByAVaultNodeSuspendedSinceIsACopy() throws {
  let admissions = try Admissions()
  let secondVaultNode = try SoftwareCompositeSigningKey()
  let third = try admissions.next { document in
    document.identities.append(
      try RosterChainVectorGenerator.vaultNode("vault-2", key: secondVaultNode, like: document.identities[0]))
    document.vaultNodes.append("vault-2")
  }
  let encoded = try admissions.signed(of: third, signer: ("vault-2", secondVaultNode))
  let held = try admissions.verify(encoded, against: third)
  let fourth = try admissions.next(after: third) { $0.identities[4].status = .suspended }
  #expect(throws: RelayAdmissionRejection.rosterNotCurrent) {
    try admissions.verifier.check(encoded, current: fourth, highestEpochSeen: 1, held: held)
  }
  #expect(throws: RelayAdmissionRejection.rosterNotCurrent) {
    try admissions.verifier.checkRepeat(encoded, current: fourth, highestEpochSeen: 1, held: held)
  }
  #expect(!admissions.verifier.raisesAlert(.rosterNotCurrent, of: encoded, current: fourth))
  // A record of the suspending roster by vault-2 is no copy.
  let fresh = try admissions.signed(of: fourth, signer: ("vault-2", secondVaultNode))
  #expect(admissions.refusal(fresh, against: fourth) == (.object(.signerNotActive), true))
}

/// A held record whose vault node's `expires` passes while the roster stays the same: a copy of it is replayed, and
/// as a repeat refused for its signer's expiry, with no alert, since its signer signed it while it could. A record
/// signed so by another identity still raises one.
@Test(.timeLimit(.minutes(1))) func aRecordedCopyAfterItsSignerExpiredRaisesNoAlert() throws {
  let admissions = try Admissions()
  let third = try admissions.next { $0.identities[0].expires = Fixture.now + 100 }
  let encoded = try admissions.signed(of: third)
  let held = try admissions.verify(encoded, against: third)
  let fourth = try admissions.next(after: third) { $0.identities[3].expires = Fixture.now + 300 }
  let byLaptop = try admissions.signed(of: fourth, signer: ("laptop", admissions.fleet.operatorKey))
  admissions.fleet.clock.set(TimeInterval(Fixture.now + 200))
  #expect(throws: RelayAdmissionRejection.object(.replayed)) {
    try admissions.verifier.check(encoded, current: third, highestEpochSeen: 1, held: held)
  }
  #expect(throws: RelayAdmissionRejection.object(.signerExpired)) {
    try admissions.verifier.checkRepeat(encoded, current: third, highestEpochSeen: 1, held: held)
  }
  #expect(!admissions.verifier.raisesAlert(.object(.signerExpired), of: encoded, current: third))
  admissions.fleet.clock.set(TimeInterval(Fixture.now + 400))
  #expect(admissions.refusal(byLaptop, against: fourth) == (.object(.signerExpired), true))
}
