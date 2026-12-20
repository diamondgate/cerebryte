import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment

// MARK: - Accepted

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDevicesRequestOpensAndChecksOutAtTheAuthority() throws {
  for trust in [Fleet.Trust.production, .development] {
    let fixture = try AuthorityFixture(trust: trust)
    let pending = try fixture.pending()
    #expect(pending.envelope.tokenID == fixture.token.id)
    #expect(pending.envelope.requestID == pending.requestID)
    #expect(try EnrollmentEnvelope(parsing: pending.envelope.encoded).encoded == pending.envelope.encoded)

    let received = try fixture.check(pending.envelope)
    #expect(received.claim == pending.claim)
    #expect(received.claim.kind == .node && received.claim.id == AuthorityFixture.deviceID)
    #expect(received.claim.identityKey.protection == AuthorityFixture.hardware)
    #expect(received.claim.confirmation == .localConsole)
    #expect(received.replacement == nil)
    let reply = try #require(received.claim.replyRecipient)
    #expect(reply.id == AuthorityFixture.deviceID && reply.prekeyID == pending.requestID)
  }
}

/// The token is hashed into the claim but not kept in it, on either side, so a stored claim cannot spend it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aClaimKeepsItsHashButNotTheToken() throws {
  let fixture = try AuthorityFixture()
  let pending = try fixture.pending()
  let received = try fixture.check(pending.envelope)
  let token = fixture.token.bytes
  for claim in [pending.claim, received.claim] {
    #expect(!Mirror(reflecting: claim).children.contains { $0.label == "token" })
    let stored = try JSONEncoder().encode(claim)
    #expect(stored.range(of: Data(token.base64EncodedString().utf8)) == nil)
    #expect(try JSONDecoder().decode(EnrollmentClaim.self, from: stored) == claim)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPresenceKeyIsProvedToo() throws {
  let fixture = try AuthorityFixture()
  let pending = try fixture.pending(kind: .operatorDevice, presence: true, confirmation: .remote)
  let grant = EnrollmentGrant(
    kind: .operatorDevice, id: AuthorityFixture.deviceID, owner: "operator", deviceClass: "mac")
  let received = try fixture.check(pending.envelope, grant: grant)
  #expect(
    received.claim.presenceKey?.publicKey
      == (try AuthorityFixture.devicePresenceKey.get().publicKey.rawRepresentation))
  #expect(received.claim.confirmation == .remote)
}

/// A replacement shows whether the old identity's key signed the request.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aReplacementIsProvenByTheOldKeyOrMarkedUnavailable() throws {
  let fixture = try AuthorityFixture()
  let oldKey = fixture.fleet.key(Fleet.mac)
  let grant = AuthorityFixture.grant(supersedes: Fleet.mac)
  let proven = try fixture.pending(superseding: (Fleet.mac, oldKey))
  #expect(
    try fixture.check(proven.envelope, grant: grant, supersededKey: oldKey.publicKey).replacement
      == .provenByOldKey)
  let unproven = try fixture.pending()
  #expect(
    try fixture.check(unproven.envelope, grant: grant, supersededKey: oldKey.publicKey).replacement
      == .oldKeyUnavailable)
}

// MARK: - Refused before the token is proven

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRequestWithoutTheTokenSpendsNothing() throws {
  let fixture = try AuthorityFixture()
  let other = try fixture.pending(bundle: fixture.bundle(token: EnrollmentToken()))
  #expect(throws: EnrollmentRequestRejection.tokenMismatch) { try fixture.check(other.envelope) }
  #expect(!EnrollmentRequestRejection.tokenMismatch.spendsToken)
}

/// The box is bound to the token's identity and the request id, so it opens for no other.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBoxMovedToAnotherIdentityOrRequestDoesNotOpen() throws {
  let fixture = try AuthorityFixture()
  let pending = try fixture.pending()
  #expect(throws: EnrollmentRequestRejection.box(.unsealFailed)) {
    try fixture.check(pending.envelope, grant: AuthorityFixture.grant(id: "mac-10"))
  }
  let moved = EnrollmentEnvelope(
    tokenID: pending.envelope.tokenID, requestID: SignedObjectHeader.newUniqueID(), box: pending.envelope.box)
  #expect(throws: EnrollmentRequestRejection.box(.unsealFailed)) { try fixture.check(moved) }
  // Sealed to the development authority, it is not addressed to a vault node.
  let development = try AuthorityFixture(trust: .development, token: fixture.token)
  #expect(throws: EnrollmentRequestRejection.box(.notARecipient)) {
    try fixture.check(try development.pending().envelope)
  }
}

/// AES-GCM does not commit to its key, so a request box with a second recipient is refused, spending nothing.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRequestBoxWithTwoRecipientsIsRefused() throws {
  let fixture = try AuthorityFixture()
  let envelope = try fixture.envelope(
    fixture.request(fixture.claim()), alsoTo: AuthorityFixture.strayRecipient())
  #expect(try SealedBox(parsing: envelope.box).recipients.count == 2)
  #expect(throws: EnrollmentRequestRejection.box(.invalidSealedPayload)) { try fixture.check(envelope) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anEnvelopeParsesExactly() throws {
  let fixture = try AuthorityFixture()
  let encoded = try fixture.pending().envelope.encoded
  var otherVersion = encoded
  otherVersion[1] = 2
  for bytes in [Data(), encoded.dropLast(), encoded + [0], otherVersion] {
    #expect(throws: EnrollmentRequestRejection.invalidRequest) {
      try EnrollmentEnvelope(parsing: Data(bytes))
    }
  }
  let largest = EnrollmentEnvelope(
    tokenID: fixture.token.id, requestID: SignedObjectHeader.newUniqueID(),
    box: Data(count: EnrollmentEnvelope.maximumCount - 38))
  #expect(try EnrollmentEnvelope(parsing: largest.encoded).box.count == EnrollmentEnvelope.maximumCount - 38)
  let oversize = EnrollmentEnvelope(
    tokenID: largest.tokenID, requestID: largest.requestID, box: largest.box + [0])
  #expect(throws: EnrollmentRequestRejection.invalidRequest) {
    try EnrollmentEnvelope(parsing: oversize.encoded)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRequestThatDoesNotParseIsRefused() throws {
  let fixture = try AuthorityFixture()
  let request = try fixture.request(fixture.claim())
  let claim = request.claim.encoded
  var badStorage = claim
  // The identity key's ML-DSA storage byte follows the version, fleet id, key hash, request id, token,
  // short("node"), short("mac-9") and long(identity key).
  let storageOffset = 2 + 16 + 32 + 16 + 16 + 5 + 6 + 4 + 2017
  badStorage[storageOffset] = 3
  let garbled: [Data] = [
    Data(), request.encoded.dropLast(), request.encoded + [0], longField(badStorage) + longField(Data()),
  ]
  for plaintext in garbled {
    let box = try SealedBox.seal(
      plaintext, to: [fixture.verifiedAuthority().recipient],
      binding: EnrollmentEnvelope.binding(
        fleetID: Fleet.fleetID, id: AuthorityFixture.deviceID, requestID: request.claim.claim.requestID))
    let envelope = EnrollmentEnvelope(
      tokenID: fixture.token.id, requestID: request.claim.claim.requestID, box: box)
    #expect(throws: EnrollmentRequestRejection.invalidRequest) { try fixture.check(envelope) }
  }
  // A proof by the old key with no superseded id in the claim.
  let stray = EnrollmentRequest(
    claim: request.claim, identityProof: request.identityProof, presenceProof: nil, supersededProof: Data([1])
  )
  #expect(throws: EnrollmentRequestRejection.invalidRequest) {
    try fixture.check(try fixture.envelope(stray))
  }
}

private func longField(_ data: Data) -> Data {
  withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
}

// MARK: - Refused after the token is proven

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aClaimMustNameThisFleetAuthorityAndRequest() throws {
  let fixture = try AuthorityFixture()
  let requestID = SignedObjectHeader.newUniqueID()
  let otherKeyHash = EnrollmentBundle.authorityKeyHash(
    of: try AuthorityFixture.otherKey.get().publicKey.rawRepresentation)
  let claims = [
    try fixture.claim(fleetID: Fleet.otherFleetID, requestID: requestID),
    try fixture.claim(requestID: SignedObjectHeader.newUniqueID()),
    try claimWithAuthorityHash(otherKeyHash, from: fixture.claim(requestID: requestID)),
  ]
  for claim in claims {
    let envelope = try fixture.envelope(fixture.request(claim), requestID: requestID)
    #expect(throws: EnrollmentRequestRejection.requestMismatch) { try fixture.check(envelope) }
  }
}

private func claimWithAuthorityHash(_ hash: Data, from sent: EncodedClaim) -> EncodedClaim {
  let claim = sent.claim
  return EncodedClaim(
    fleetID: claim.fleetID, authorityKeyHash: hash, requestID: claim.requestID, token: sent.token,
    kind: claim.kind,
    id: claim.id, identityKey: claim.identityKey, presenceKey: claim.presenceKey, replyKey: claim.replyKey,
    confirmation: claim.confirmation, supersedes: claim.supersedes)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aClaimMustAskForTheTokensIdentity() throws {
  let fixture = try AuthorityFixture()
  #expect(throws: EnrollmentRequestRejection.grantMismatch) {
    try fixture.check(fixture.envelope(fixture.request(fixture.claim(kind: .agent))))
  }
  // Naming a superseded id the token does not name.
  let claim = try fixture.claim(supersedes: Fleet.otherMac)
  let request = try fixture.request(
    claim,
    supersededProof: ProofOfPossession.sign(
      .superseded, of: claim.claim, with: fixture.fleet.key(Fleet.otherMac)))
  #expect(throws: EnrollmentRequestRejection.grantMismatch) {
    try fixture.check(
      fixture.envelope(request), grant: AuthorityFixture.grant(supersedes: Fleet.mac),
      supersededKey: fixture.fleet.key(Fleet.mac).publicKey)
  }
  #expect(throws: EnrollmentRequestRejection.grantMismatch) { try fixture.check(fixture.envelope(request)) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyNewKeyMustBeValidAndDistinct() throws {
  let fixture = try AuthorityFixture()
  let device = try AuthorityFixture.deviceKey.get()
  var unreduced = try PrekeyPrivateKey().publicKeyRepresentation
  unreduced[0] = 0xFF
  unreduced[1] = 0xFF
  let claims = [
    try fixture.claim(identityKey: Data(device.publicKey.rawRepresentation.dropLast())),
    try fixture.claim(replyKey: unreduced),
    try fixture.claim(replyKey: Data(count: 32)),
    try fixture.claim(
      presenceKey: RosterPublicKey(
        publicKey: device.publicKey.rawRepresentation, protection: AuthorityFixture.hardware)),
    try fixture.claim(
      presenceKey: RosterPublicKey(publicKey: Data(count: 2017), protection: AuthorityFixture.hardware)),
  ]
  let grant = EnrollmentGrant(
    kind: .node, id: AuthorityFixture.deviceID, owner: "operator", deviceClass: "mac")
  for claim in claims {
    let request = try fixture.request(claim, presenceProof: claim.claim.presenceKey.map { _ in Data() })
    #expect(throws: EnrollmentRequestRejection.invalidKey) {
      try fixture.check(fixture.envelope(request), grant: grant)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func eachProofMustBePresentAndByItsOwnKey() throws {
  let fixture = try AuthorityFixture()
  let device = try AuthorityFixture.deviceKey.get()
  let presence = try AuthorityFixture.devicePresenceKey.get()
  let other = try AuthorityFixture.otherKey.get()
  let presenceKey = RosterPublicKey(
    publicKey: presence.publicKey.rawRepresentation, protection: AuthorityFixture.hardware)
  let claim = try fixture.claim(presenceKey: presenceKey)
  let identityProof = try ProofOfPossession.sign(.identity, of: claim.claim, with: device)
  let presenceProof = try ProofOfPossession.sign(.presence, of: claim.claim, with: presence)
  let otherClaim = try fixture.claim(presenceKey: presenceKey)
  let requests = [
    // Missing: an empty proof.
    try fixture.request(claim, identityProof: Data(), presenceProof: presenceProof),
    try fixture.request(claim, identityProof: identityProof, presenceProof: Data()),
    // By another key.
    try fixture.request(
      claim, identityProof: ProofOfPossession.sign(.identity, of: claim.claim, with: other),
      presenceProof: presenceProof),
    try fixture.request(
      claim, identityProof: identityProof,
      presenceProof: ProofOfPossession.sign(.presence, of: claim.claim, with: other)),
    // By the right key, in the other role.
    try fixture.request(
      claim, identityProof: ProofOfPossession.sign(.presence, of: claim.claim, with: device),
      presenceProof: presenceProof),
    try fixture.request(
      claim, identityProof: identityProof,
      presenceProof: ProofOfPossession.sign(.identity, of: claim.claim, with: presence)),
    // Over another claim.
    try fixture.request(
      claim, identityProof: ProofOfPossession.sign(.identity, of: otherClaim.claim, with: device),
      presenceProof: presenceProof),
  ]
  let grant = EnrollmentGrant(
    kind: .node, id: AuthorityFixture.deviceID, owner: "operator", deviceClass: "mac")
  for request in requests {
    #expect(throws: EnrollmentRequestRejection.invalidProof) {
      try fixture.check(fixture.envelope(request), grant: grant)
    }
  }
  _ = try fixture.check(
    fixture.envelope(fixture.request(claim, identityProof: identityProof, presenceProof: presenceProof)),
    grant: grant)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anOldKeysProofMustBeByTheSupersededIdentity() throws {
  let fixture = try AuthorityFixture()
  let oldKey = fixture.fleet.key(Fleet.mac)
  let grant = AuthorityFixture.grant(supersedes: Fleet.mac)
  let claim = try fixture.claim(supersedes: Fleet.mac)
  for proof in [
    try ProofOfPossession.sign(.superseded, of: claim.claim, with: fixture.fleet.key(Fleet.otherMac)),
    try ProofOfPossession.sign(.identity, of: claim.claim, with: oldKey), Data(),
  ] {
    let envelope = try fixture.envelope(fixture.request(claim, supersededProof: proof))
    #expect(throws: EnrollmentRequestRejection.invalidProof) {
      try fixture.check(envelope, grant: grant, supersededKey: oldKey.publicKey)
    }
  }
  // Without the old identity's key, its proof cannot be judged, so it is refused.
  let proven = try fixture.envelope(
    fixture.request(
      claim, supersededProof: ProofOfPossession.sign(.superseded, of: claim.claim, with: oldKey)))
  #expect(throws: EnrollmentRequestRejection.invalidProof) { try fixture.check(proven, grant: grant) }
  #expect(
    try fixture.check(proven, grant: grant, supersededKey: oldKey.publicKey).replacement == .provenByOldKey)
}

// MARK: - Preparation

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDevicePreparesOnlyAConsistentRequest() throws {
  let fixture = try AuthorityFixture()
  let device = EnrollmentKey(
    signer: try AuthorityFixture.deviceKey.get(), protection: AuthorityFixture.hardware)
  let authority = try fixture.verifiedAuthority()
  #expect(throws: EnrollmentPreparationError.authorityMismatch) {
    try PendingEnrollment(
      bundle: fixture.bundle(key: try AuthorityFixture.otherKey.get().publicKey), authority: authority,
      kind: .node,
      id: "mac-9", identityKey: device, replyKey: PrekeyPrivateKey(), confirmation: .localConsole)
  }
  let invalid: [(id: String, presence: EnrollmentKey?, superseding: String?)] = [
    ("bad id", nil, nil), ("mac-9", device, nil), ("mac-9", nil, "mac-9"), ("mac-9", nil, "bad id"),
  ]
  for (id, presence, superseding) in invalid {
    #expect(throws: EnrollmentPreparationError.invalidIdentity) {
      try PendingEnrollment(
        bundle: fixture.bundle(), authority: authority, kind: .node, id: id, identityKey: device,
        presenceKey: presence,
        replyKey: PrekeyPrivateKey(), confirmation: .localConsole,
        superseding: superseding.map { ($0, fixture.fleet.key(Fleet.mac)) })
    }
  }
}

// MARK: - Properties

/// Every single-bit change to an envelope is refused, never trapped on, and never accepted.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyBitFlipOfARequestIsRefused() throws {
  let fixture = try AuthorityFixture()
  let encoded = try fixture.pending().envelope.encoded
  var generator = SystemRandomNumberGenerator()
  let header = Array(0..<(2 + 16 + 16 + 4 + 80))
  let positions = header + (0..<200).map { _ in Int.random(in: 0..<encoded.count * 8, using: &generator) / 8 }
  for byte in positions {
    var flipped = encoded
    flipped[byte] ^= 1 << UInt8.random(in: 0..<8, using: &generator)
    let envelope: EnrollmentEnvelope
    do {
      envelope = try EnrollmentEnvelope(parsing: flipped)
    } catch {
      continue
    }
    #expect(throws: EnrollmentRequestRejection.self) { try fixture.check(envelope) }
  }
}

/// A claim survives encoding exactly, with and without each optional field.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func claimsRoundTrip() throws {
  let fixture = try AuthorityFixture()
  let presence = RosterPublicKey(publicKey: Data(count: 7), protection: AuthorityFixture.software)
  for claim in [
    try fixture.claim(), try fixture.claim(presenceKey: presence), try fixture.claim(supersedes: Fleet.mac),
    try fixture.claim(presenceKey: presence, supersedes: Fleet.mac),
  ] {
    let parsed = try EncodedClaim(parsing: claim.encoded)
    #expect(parsed.encoded == claim.encoded && parsed.claim == claim.claim)
    #expect(parsed.token.hash == claim.token.hash)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func requestReasonsAreStableAndSayWhetherTheTokenIsSpent() {
  let reasons: [(EnrollmentRequestRejection, String, Bool)] = [
    (.invalidRequest, "invalid_request", false), (.box(.unsealFailed), "payload_unseal_failed", false),
    (.tokenMismatch, "token_mismatch", false), (.requestMismatch, "request_mismatch", true),
    (.grantMismatch, "grant_mismatch", true), (.invalidKey, "invalid_key", true),
    (.invalidProof, "invalid_proof", true),
  ]
  for (rejection, reason, spends) in reasons {
    #expect(rejection.reason == reason && rejection.spendsToken == spends)
  }
  #expect(
    EnrollmentPreparationError.allCases.map(\.rawValue) == [
      "authority_mismatch", "invalid_identity", "signing_failed", "sealing_failed",
    ])
}
