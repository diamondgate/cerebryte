import Foundation
import Testing

@testable import CerebryteProtocol

// MARK: - Acceptance

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodesPrekeyIsAcceptedAndCanBeSealedTo() throws {
  let fixture = try PrekeyFixture()
  let key = try PrekeyPrivateKey()
  let encoded = try fixture.prekey(by: "worker-1", key: key)
  let prekey = try fixture.verifier().check(encoded)
  let header = try SignedObject(parsing: encoded).header
  #expect(prekey.node == "worker-1")
  #expect(prekey.prekeyID == header.uniqueID)
  #expect(prekey.issuedAt == header.issuedAt && prekey.expiresAt == header.expiresAt)
  #expect(prekey.encoded == encoded)
  #expect(prekey.rosterContentHash == fixture.roster.contentHash)
  #expect(!prekey.acceptedUnderDevelopmentKey)
  #expect(prekey.recipient.id == "worker-1" && prekey.recipient.prekeyID == header.uniqueID)

  let box = try SealedBox.seal(Data("payload".utf8), to: [prekey.recipient], binding: sealBinding)
  let opened = try SealedBox(parsing: box).open(
    as: "worker-1", binding: sealBinding, minimumSuite: .compositeMLDSA65ECDSAP256,
    privateKey: { $0 == prekey.prekeyID ? key : nil })
  #expect(opened == Data("payload".utf8))
}

/// Publishing a prekey needs no grant: a vault node, which holds no worker role, may publish one.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anyNodeMayPublishAPrekey() throws {
  let fixture = try PrekeyFixture()
  #expect(try fixture.verifier().check(fixture.prekey(by: "vault-1")).node == "vault-1")
}

/// A submitter reads a prekey many times, so it never records one against replay: the same prekey, and a copy
/// with a mirrored signature, are each accepted again as the same prekey.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrekeyIsAcceptedEveryTimeItIsRead() throws {
  let fixture = try PrekeyFixture()
  let verifier = fixture.verifier()
  let encoded = try fixture.prekey(by: "worker-1")
  let first = try verifier.check(encoded)
  let again = try verifier.check(encoded)
  let object = try SignedObject(parsing: encoded)
  let slot = object.signatures[0]
  let mirrored = reframe(
    object,
    signatures: [
      SignatureSlot(
        signer: slot.signer, role: slot.role,
        signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
    ])
  let fromMirror = try verifier.check(mirrored)
  #expect(first.prekeyID == again.prekeyID && again.prekeyID == fromMirror.prekeyID)
  #expect(fromMirror.encoded == mirrored)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrekeyCheckedUnderADevelopmentRosterIsMarked() throws {
  let fixture = try PrekeyFixture(development: true)
  #expect(try fixture.verifier().check(fixture.prekey(by: "worker-1")).acceptedUnderDevelopmentKey)
}

// MARK: - Signers

@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyANodeSignsAPrekey() throws {
  let fixture = try PrekeyFixture()
  for signer in ["laptop", "console-1"] {
    #expect(throws: PrekeyRejection.signersNotAuthorized) {
      try fixture.verifier().check(fixture.prekey(by: signer))
    }
  }
}

/// A prekey carries its node's identity signature alone.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPresenceSignatureIsRefused() throws {
  let fixture = try PrekeyFixture()
  #expect(throws: PrekeyRejection.signersNotAuthorized) {
    try fixture.verifier().check(fixture.prekey(by: "vault-1", presence: fixture.vaultPresence))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDevelopmentKeyDoesNotSignAPrekey() throws {
  for development in [false, true] {
    let fixture = try PrekeyFixture(development: development)
    #expect(throws: PrekeyRejection.object(.developmentSignerNotAccepted)) {
      try fixture.verifier().check(
        fixture.prekey(signer: .developmentKey, signingKey: fixture.rosters.developmentKey))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSuspendedOrExpiredNodesPrekeyIsRefused() throws {
  let fixture = try PrekeyFixture()
  let encoded = try fixture.prekey(by: "worker-1")
  let suspended = try fixture.successor { $0.identities[2].status = .suspended }
  #expect(throws: PrekeyRejection.object(.signerNotActive)) {
    try fixture.verifier(roster: suspended).check(encoded)
  }
  let expired = try fixture.successor { $0.identities[2].expires = Fixture.now - 1 }
  #expect(throws: PrekeyRejection.object(.signerExpired)) {
    try fixture.verifier(roster: expired).check(encoded)
  }
}

// MARK: - Freshness

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrekeyMayBeSealedToForUpToFortyEightHours() throws {
  let fixture = try PrekeyFixture()
  #expect(PrekeyVerifier.maximumLifetime == 172_800)
  _ = try fixture.verifier().check(fixture.prekey(by: "worker-1", lifetime: 172_800))
  #expect(throws: PrekeyRejection.object(.lifetimeTooLong)) {
    try fixture.verifier().check(fixture.prekey(by: "worker-1", lifetime: 172_801))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func validityHasTheClockToleranceAtEachEnd() throws {
  let fixture = try PrekeyFixture()
  let now = Fixture.now
  _ = try fixture.verifier().check(fixture.prekey(by: "worker-1", issuedAt: now + 120))
  #expect(throws: PrekeyRejection.object(.notYetValid)) {
    try fixture.verifier().check(fixture.prekey(by: "worker-1", issuedAt: now + 121))
  }
  _ = try fixture.verifier().check(fixture.prekey(by: "worker-1", issuedAt: now - 3720, lifetime: 3600))
  #expect(throws: PrekeyRejection.object(.expired)) {
    try fixture.verifier().check(fixture.prekey(by: "worker-1", issuedAt: now - 3721, lifetime: 3600))
  }
}

/// An epoch rise makes every prekey signed under the old epoch stale.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrekeyFromBeforeAnEpochRiseIsStale() throws {
  let fixture = try PrekeyFixture()
  let encoded = try fixture.prekey(by: "worker-1")
  let raised = try fixture.successor { $0.epoch = 2 }
  #expect(throws: PrekeyRejection.object(.staleEpoch)) {
    try fixture.verifier(roster: raised).check(encoded)
  }
  _ = try fixture.verifier(roster: raised).check(fixture.prekey(by: "worker-1", epoch: 2, rosterVersion: 2))
  // The roster's own epoch is a floor even when the caller passes a lower highest epoch seen.
  for highestEpochSeen: UInt64 in [0, 1] {
    #expect(throws: PrekeyRejection.object(.staleEpoch)) {
      try PrekeyVerifier(roster: raised, highestEpochSeen: highestEpochSeen, clock: ManualClock(Fixture.now))
        .check(encoded)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theHeaderMustBeAPrekeysForThisFleet() throws {
  let fixture = try PrekeyFixture()
  let cases: [(Data, SignedObjectRejection)] = [
    (try fixture.prekey(by: "worker-1", audience: "workers"), .wrongAudience),
    (try fixture.prekey(by: "worker-1", fleetID: Fixture.otherFleet), .wrongFleet),
    (try fixture.prekey(by: "worker-1", type: .heartbeat), .unexpectedObjectType),
    (try fixture.prekey(by: "worker-1", rosterVersion: 2), .rosterStale),
  ]
  for (encoded, reason) in cases {
    #expect(throws: PrekeyRejection.object(reason)) { try fixture.verifier().check(encoded) }
  }
}

// MARK: - Body

@Test(.timeLimit(.minutes(1)), .diagRecorded) func thePublicKeyMustBeAnXWingKeyOf1216Bytes() throws {
  let fixture = try PrekeyFixture()
  let valid = try PrekeyPrivateKey().publicKeyRepresentation
  for key in [valid.dropLast(), valid + [0], Data(), Data(count: 32)] {
    #expect(throws: PrekeyRejection.invalidPublicKey) {
      try fixture.verifier().check(
        fixture.prekey(by: "worker-1", body: try JSONEncoder().encode(PrekeyBody(publicKey: key))))
    }
  }
}

/// A key the parser takes but no box can be sealed to, such as one whose ML-KEM part holds a coefficient of q or
/// more, is refused: otherwise one node's prekey would make every box sealed to it fail.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aKeyNoBoxCanBeSealedToIsRefused() throws {
  let fixture = try PrekeyFixture()
  var unreduced = try PrekeyPrivateKey().publicKeyRepresentation
  unreduced[0] = 0xFF
  unreduced[1] = 0xFF
  #expect(throws: PrekeyRejection.invalidPublicKey) {
    try fixture.verifier().check(
      fixture.prekey(by: "worker-1", body: try JSONEncoder().encode(PrekeyBody(publicKey: unreduced))))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theBodyIsStrictIJSON() throws {
  let fixture = try PrekeyFixture()
  let key = try PrekeyPrivateKey().publicKeyRepresentation.base64EncodedString()
  let cases: [(String, StrictJSONBodyError)] = [
    (#"{"public_key":"\#(key)","next":1}"#, .unknownField),
    (#"{"public_key":"\#(key)","public_key":"\#(key)"}"#, .duplicateMemberName),
    (#"{}"#, .malformedBody),
    (#"{"public_key":null}"#, .malformedBody),
    (#"{"public_key":"not base64!"}"#, .malformedBody),
    (#"{"public_key":1.0}"#, .nonIntegerNumber),
  ]
  for (body, reason) in cases {
    #expect(throws: PrekeyRejection.body(reason)) {
      try fixture.verifier().check(fixture.prekey(by: "worker-1", body: Data(body.utf8)))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func rejectionReasonsAreStable() {
  #expect(PrekeyRejection.object(.expired).reason == "expired")
  #expect(PrekeyRejection.signersNotAuthorized.reason == "signers_not_authorized")
  #expect(PrekeyRejection.body(.unknownField).reason == "unknown_field")
  #expect(PrekeyRejection.invalidPublicKey.reason == "invalid_public_key")
}

// MARK: - Fixture

/// A production roster (or a development one) whose vault node also has a presence key, and prekeys signed under
/// it at ``Fixture/now``.
struct PrekeyFixture {
  let rosters: RosterFixture
  let roster: VerifiedRoster
  let vaultPresence: SoftwareCompositeSigningKey
  let development: Bool

  init(development: Bool = false) throws {
    let fixture = try RosterFixture()
    rosters = fixture
    vaultPresence = try Self.sharedPresence.get()
    var document = try fixture.genesis()
    document.identities[0].presenceKey = RosterPublicKey(
      publicKey: vaultPresence.publicKey.rawRepresentation,
      protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware))
    self.development = development
    roster =
      development
      ? try fixture.developmentVerifier().verify(
        try fixture.signedByDevelopmentKey(document), current: nil, highestEpochSeen: 0)
      : try fixture.productionVerifier().verify(
        try fixture.signedByVaultAndConsole(document, rosterVersion: 0), current: nil, highestEpochSeen: 0)
  }

  private static let sharedPresence = Result { try SoftwareCompositeSigningKey() }

  func verifier(roster: VerifiedRoster? = nil) -> PrekeyVerifier {
    let roster = roster ?? self.roster
    return PrekeyVerifier(
      roster: roster, highestEpochSeen: roster.document.epoch, clock: ManualClock(Fixture.now))
  }

  /// The next roster, with `change` applied, signed as the trust mode requires.
  func successor(_ change: (inout RosterDocument) -> Void) throws -> VerifiedRoster {
    var next = roster.document
    next.version += 1
    next.previousHash = roster.contentHash
    change(&next)
    if development {
      return try rosters.developmentVerifier().verify(
        try rosters.signedByDevelopmentKey(next, rosterVersion: 1), current: roster, highestEpochSeen: 1)
    }
    return try rosters.productionVerifier().verify(
      try rosters.signedByVaultAndConsole(next, rosterVersion: 1), current: roster, highestEpochSeen: 1)
  }

  func key(of id: String) -> SoftwareCompositeSigningKey {
    switch id {
    case "vault-1": return rosters.vaultNode
    case "console-1": return rosters.console
    case "laptop": return rosters.operatorKey
    default: return rosters.worker
    }
  }

  func prekey(
    by id: String, key: PrekeyPrivateKey? = nil, issuedAt: Int64 = Fixture.now, lifetime: Int64 = 86_400,
    epoch: UInt64 = 1, rosterVersion: UInt64 = 1, audience: String = "fleet", fleetID: UUID = Fixture.fleet,
    type: ObjectType = .prekey, body: Data? = nil, presence: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try prekey(
      signer: .rosterKey(id), signingKey: self.key(of: id), key: key, issuedAt: issuedAt, lifetime: lifetime,
      epoch: epoch, rosterVersion: rosterVersion, audience: audience, fleetID: fleetID, type: type,
      body: body,
      presence: presence)
  }

  func prekey(
    signer: SignerReference, signingKey: SoftwareCompositeSigningKey, key: PrekeyPrivateKey? = nil,
    issuedAt: Int64 = Fixture.now, lifetime: Int64 = 86_400, epoch: UInt64 = 1, rosterVersion: UInt64 = 1,
    audience: String = "fleet", fleetID: UUID = Fixture.fleet, type: ObjectType = .prekey, body: Data? = nil,
    presence: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: epoch,
      rosterVersion: rosterVersion, signer: signer, presenceSigner: presence.map { _ in signer },
      audience: audience)
    let publicKey = try (key ?? PrekeyPrivateKey()).publicKeyRepresentation
    let body = try body ?? JSONEncoder().encode(PrekeyBody(publicKey: publicKey))
    let signers: [ObjectSigner] =
      [.identity(signer, signingKey)] + (presence.map { [.presence(signer, $0)] } ?? [])
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }
}
