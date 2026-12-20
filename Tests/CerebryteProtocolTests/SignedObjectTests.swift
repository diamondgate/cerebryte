import CerebryteProtocol
import Crypto
import Foundation
import Testing

// MARK: - Round trip and layout

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signedObjectRoundTripsThroughItsEncoding() throws {
  let key = try SoftwareCompositeSigningKey()
  let header = try Fixture.header()
  let object = try SignedObject.sign(
    header: header, body: Fixture.body, signers: [.identity(.rosterKey("alice"), key)])
  let parsed = try SignedObject(parsing: object.encoded)
  #expect(parsed.header == header)
  #expect(parsed.body == Fixture.body)
  #expect(parsed.salt.count == 32)
  #expect(parsed.encoded == object.encoded)
  #expect(parsed.signatures.map(\.signer) == [.rosterKey("alice")])
  #expect(parsed.signatures.map(\.role) == [.identity])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func protectedHeaderLayoutMatchesTheSpec() throws {
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: try ObjectType("t"),
    fleetID: Fixture.fleet, uniqueID: Fixture.otherFleet, issuedAt: 0x0102, expiresAt: 0x0304, epoch: 5,
    rosterVersion: 6, signer: .rosterKey("ab"), presenceSigner: .rosterKey("c"), audience: "w")
  let object = try SignedObject.sign(
    header: header, body: Data("{}".utf8),
    signers: [
      .identity(.rosterKey("ab"), try SoftwareCompositeSigningKey()),
      .presence(.rosterKey("c"), try SoftwareCompositeSigningKey()),
    ])
  var expected = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x01, 0x74])
  expected += withUnsafeBytes(of: Fixture.fleet.uuid) { Data($0) }
  expected += withUnsafeBytes(of: Fixture.otherFleet.uuid) { Data($0) }
  expected += Data([0, 0, 0, 0, 0, 0, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0x03, 0x04])
  expected += Data([0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 6])
  expected += Data([0x02, 0x01, 0x02, 0x61, 0x62, 0x01, 0x01, 0x01, 0x63, 0x02])
  expected += Data([0x01, 0x77])
  #expect(object.encodedHeader == expected)
  #expect(object.encoded.prefix(4) == Data([0, 0, 0, UInt8(expected.count)]))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func bodyDigestIsSaltedSHA256OfTheBody() throws {
  let object = try signed()
  #expect(object.bodyDigest == Data(SHA256.hash(data: object.salt + object.body)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureCoversHeaderAndBodyDigestUnderTheObjectNamespaceContext() throws
{
  let key = try SoftwareCompositeSigningKey()
  let object = try signed(key: key)
  let signature = try #require(object.signatures.first?.signature)
  try key.publicKey.verify(
    signature, for: signatureInput(of: object), context: Data("cerebryte/v1/object/job-spec".utf8))
  for other in ["cerebryte/v1/job-spec", "cerebryte/v1/object/roster"] {
    #expect(throws: CompositeSignatureError.invalidSignature) {
      try key.publicKey.verify(signature, for: signatureInput(of: object), context: Data(other.utf8))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func freshSaltAndUniqueIDOnEverySigning() throws {
  let key = try SoftwareCompositeSigningKey()
  let header = try Fixture.header()
  let first = try SignedObject.sign(
    header: header, body: Fixture.body, signers: [.identity(.rosterKey("alice"), key)])
  let second = try SignedObject.sign(
    header: header, body: Fixture.body, signers: [.identity(.rosterKey("alice"), key)])
  #expect(first.salt != second.salt)
  #expect(SignedObjectHeader.newUniqueID() != SignedObjectHeader.newUniqueID())
}

// MARK: - Content hash never covers signatures

@Test(.timeLimit(.minutes(1)), .diagRecorded) func contentHashIgnoresSignatureBytes() throws {
  let object = try signed()
  let slot = try #require(object.signatures.first)
  let mirrored = SignatureSlot(
    signer: slot.signer, role: slot.role,
    signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
  let reparsed = try SignedObject(parsing: reframe(object, signatures: [mirrored]))
  #expect(reparsed.encoded != object.encoded)
  #expect(reparsed.contentHash == object.contentHash)
  #expect(object.contentHash == Data(SHA256.hash(data: signatureInput(of: object))))
}

// MARK: - Strict parsing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyTruncationIsMalformed() throws {
  let encoded = try signed().encoded
  for length in 0..<encoded.count {
    #expect(throws: SignedObjectRejection.malformed) { try SignedObject(parsing: encoded.prefix(length)) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func trailingBytesAreMalformed() throws {
  let encoded = try signed().encoded
  #expect(throws: SignedObjectRejection.malformed) { try SignedObject(parsing: encoded + [0x00]) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func bodySectionShorterThanTheSaltIsMalformed() throws {
  let object = try signed()
  var bytes = Data()
  bytes += withUnsafeBytes(of: UInt32(object.encodedHeader.count).bigEndian) { Data($0) }
  bytes += object.encodedHeader + object.bodyDigest
  bytes += Data([0, 0, 0, 31]) + object.salt.prefix(31)
  bytes += object.encoded.suffix(
    from: object.encoded.startIndex + 4 + object.encodedHeader.count + 32 + 4 + 32 + object.body.count)
  #expect(throws: SignedObjectRejection.malformed) { try SignedObject(parsing: bytes) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [(1, 1), (2, 0)])
func newerProtocolVersionsAreUnsupported(major: Int, minor: Int) throws {
  let object = try signed(header: try Fixture.header(version: ProtocolVersion(major: major, minor: minor)))
  #expect(throws: SignedObjectRejection.unsupportedProtocolVersion) {
    try SignedObject(parsing: object.encoded)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func protocolVersionBelowTheFloorIsRefused() throws {
  let object = try signed(header: try Fixture.header(version: ProtocolVersion(major: 0, minor: 9)))
  #expect(throws: SignedObjectRejection.protocolVersionBelowFloor) {
    try SignedObject(parsing: object.encoded)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureCountMustBeOneOrTwo() throws {
  let object = try signed()
  let slot = try #require(object.signatures.first)
  let presence = SignatureSlot(signer: .rosterKey("bob"), role: .presence, signature: slot.signature)
  #expect(throws: SignedObjectRejection.malformed) {
    try SignedObject(parsing: reframe(object, signatures: []))
  }
  #expect(throws: SignedObjectRejection.malformed) {
    try SignedObject(parsing: reframe(object, signatures: [slot, presence, presence]))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func unknownRoleAndSignerKindBytesAreMalformed() throws {
  let encoded = try signed().encoded
  let header = try SignedObject(parsing: encoded)
  // Single slot for "alice": kind byte, length, five id bytes, role byte, then the signature.
  let slotStart = encoded.count - header.signatures[0].signature.count - 4 - 1 - 7
  #expect(encoded[encoded.startIndex + slotStart] == 0x01)
  for (offset, value) in [(0, UInt8(0x04)), (0, 0x00), (7, 0x03), (7, 0x00)] {
    var tampered = encoded
    tampered[tampered.startIndex + slotStart + offset] = value
    #expect(throws: SignedObjectRejection.malformed) { try SignedObject(parsing: tampered) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func headerTrailingBytesAreMalformed() throws {
  let object = try signed()
  #expect(throws: SignedObjectRejection.malformed) {
    try SignedObject(
      parsing: reframe(object, header: object.encodedHeader + [0x00], signatures: object.signatures))
  }
}

// MARK: - Signer list (protected header field 11)

@Test(.timeLimit(.minutes(1)), .diagRecorded) func strippingAddingOrRelabelingASlotIsASignerListMismatch() throws {
  let alice = try SoftwareCompositeSigningKey()
  let presenceKey = try SoftwareCompositeSigningKey()
  let cosigned = try SignedObject.sign(
    header: try Fixture.header(presenceSigner: .rosterKey("carol")), body: Fixture.body,
    signers: [.identity(.rosterKey("alice"), alice), .presence(.rosterKey("carol"), presenceKey)])
  let identity = cosigned.signatures[0]
  let presence = cosigned.signatures[1]
  let single = try signed(key: alice)
  let attempts: [(SignedObject, [SignatureSlot])] = [
    (cosigned, [identity]),
    (cosigned, [presence, identity]),
    (
      cosigned,
      [identity, SignatureSlot(signer: .rosterKey("dave"), role: .presence, signature: presence.signature)]
    ),
    (
      cosigned,
      [identity, SignatureSlot(signer: .rosterKey("carol"), role: .identity, signature: presence.signature)]
    ),
    (single, [single.signatures[0], presence]),
    (single, [single.signatures[0], single.signatures[0]]),
    (
      single,
      [SignatureSlot(signer: .rosterKey("bob"), role: .identity, signature: single.signatures[0].signature)]
    ),
  ]
  for (object, slots) in attempts {
    #expect(throws: SignedObjectRejection.signerListMismatch) {
      try SignedObject(parsing: reframe(object, signatures: slots))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func headerSignerListMustBeOneIdentityThenAtMostOnePresence() throws {
  let object = try signed()
  let audience = Data(Fixture.audience.utf8)
  let alice = SignerReference.rosterKey("alice")
  let invalid: [Data] = [
    Data([0x00]),
    Data([0x01]) + label(alice, .presence),
    Data([0x02]) + label(alice, .identity) + label(alice, .identity),
    Data([0x02]) + label(alice, .presence) + label(alice, .identity),
    Data([0x03]) + label(alice, .identity) + label(alice, .presence) + label(.rosterKey("bob"), .presence),
    Data([0x01, 0x01, 0x05]) + Data("alice".utf8) + [0x03],
  ]
  for list in invalid {
    #expect(throws: SignedObjectRejection.malformed) {
      try SignedObject(
        parsing: reframe(
          object, header: header(object, signerList: list, audience: audience), signatures: object.signatures)
      )
    }
  }
}

// MARK: - Header field rules

// Tokens are checked on the raw bytes: a UTF-8 BOM must not be stripped by string decoding.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func nonTokenBytesInTheHeaderAreMalformed() throws {
  let object = try signed()
  let signerList = Data([0x01]) + label(.rosterKey("alice"), .identity)
  for audience in [
    Data([0xEF, 0xBB, 0xBF]) + Data("worker-1".utf8), Data("worker 1".utf8), Data([0xC3, 0xA9]),
  ] {
    #expect(throws: SignedObjectRejection.malformed) {
      try SignedObject(
        parsing: reframe(
          object, header: header(object, signerList: signerList, audience: audience),
          signatures: object.signatures))
    }
  }
  let bomSigner = Data([0x01, 0x01, 0x08, 0xEF, 0xBB, 0xBF]) + Data("alice".utf8) + [0x01]
  #expect(throws: SignedObjectRejection.malformed) {
    try SignedObject(
      parsing: reframe(
        object, header: header(object, signerList: bomSigner, audience: Data(Fixture.audience.utf8)),
        signatures: object.signatures))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func expiryNotAfterIssuedAtIsMalformed() throws {
  let object = try signed()
  var bytes = object.encodedHeader
  let issuedAtOffset = 6 + 1 + Fixture.objectType.utf8.count + 32
  bytes.replaceSubrange(
    issuedAtOffset + 8..<issuedAtOffset + 16, with: bytes[issuedAtOffset..<issuedAtOffset + 8])
  #expect(throws: SignedObjectRejection.malformed) {
    try SignedObject(parsing: reframe(object, header: bytes, signatures: object.signatures))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func objectTypeNamesAreBoundedByTheContextLimit() throws {
  _ = try ObjectType(String(repeating: "a", count: 235))
  for invalid in ["", String(repeating: "a", count: 236), "job spec", "jöb", "job\u{0}", "\u{FEFF}job"] {
    #expect(throws: SignedObjectRejection.malformed) { try ObjectType(invalid) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func encoderRefusesInvalidHeaders() throws {
  let key = try SoftwareCompositeSigningKey()
  var header = try Fixture.header()
  header.expiresAt = header.issuedAt
  #expect(throws: SignedObjectEncodingError.invalidHeader) {
    try SignedObject.sign(header: header, body: Fixture.body, signers: [.identity(.rosterKey("alice"), key)])
  }
  header = try Fixture.header(audience: "")
  #expect(throws: SignedObjectEncodingError.invalidHeader) {
    try SignedObject.sign(header: header, body: Fixture.body, signers: [.identity(.rosterKey("alice"), key)])
  }
  header = try Fixture.header(signer: .rosterKey("has space"))
  #expect(throws: SignedObjectEncodingError.invalidHeader) {
    try SignedObject.sign(
      header: header, body: Fixture.body, signers: [.identity(.rosterKey("has space"), key)])
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func encoderRequiresSignersMatchingTheHeaderInOrder() throws {
  let key = try SoftwareCompositeSigningKey()
  let header = try Fixture.header(presenceSigner: .rosterKey("carol"))
  let attempts: [[ObjectSigner]] = [
    [],
    [.identity(.rosterKey("alice"), key)],
    [.presence(.rosterKey("carol"), key), .identity(.rosterKey("alice"), key)],
    [.identity(.rosterKey("bob"), key), .presence(.rosterKey("carol"), key)],
    [.identity(.rosterKey("alice"), key), .presence(.rosterKey("dave"), key)],
  ]
  for signers in attempts {
    #expect(throws: SignedObjectEncodingError.invalidSigners) {
      try SignedObject.sign(header: header, body: Fixture.body, signers: signers)
    }
  }
}

// MARK: - Helpers

func signed(
  header: SignedObjectHeader? = nil, body: Data = Fixture.body, key: SoftwareCompositeSigningKey? = nil
) throws -> SignedObject {
  let header = try header ?? Fixture.header()
  return try SignedObject.sign(
    header: header, body: body, signers: [.identity(header.signer, try key ?? SoftwareCompositeSigningKey())])
}
