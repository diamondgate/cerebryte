import CerebryteProtocol
import Crypto
import Foundation
import Testing

// MARK: - RFC 10073 vectors

@Test(.timeLimit(.minutes(1)), .diagRecorded) func rfcVectorWithEmptyContextVerifies() throws {
  let vector = try RFC10073Vector.load()
  let key = try CompositePublicKey(rawRepresentation: vector.publicKey)
  try key.verify(vector.signature, for: vector.message, context: Data())
}

// The published sWithContext carries a high-S ECDSA half; RFC 10073 accepts it, so we do too.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func rfcVectorWithContextVerifiesDespiteHighS() throws {
  let vector = try RFC10073Vector.load()
  let key = try CompositePublicKey(rawRepresentation: vector.publicKey)
  #expect(try isHighS(ecdsaHalf(of: vector.signatureWithContext)))
  try key.verify(vector.signatureWithContext, for: vector.message, context: vector.context)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func rfcVectorsFailUnderTheOtherContext() throws {
  let vector = try RFC10073Vector.load()
  let key = try CompositePublicKey(rawRepresentation: vector.publicKey)
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try key.verify(vector.signature, for: vector.message, context: vector.context)
  }
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try key.verify(vector.signatureWithContext, for: vector.message, context: Data())
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func rfcPublicKeyRoundTripsByteForByte() throws {
  let vector = try RFC10073Vector.load()
  #expect(try CompositePublicKey(rawRepresentation: vector.publicKey).rawRepresentation == vector.publicKey)
}

// RFC 10073 Appendix D: M' for M = 00..09, without and with an 8-byte ctx.
private let appendixDPrefixAndLabel = [
  "436f6d706f73697465416c676f726974686d5369676e61747572657332303235",
  "434f4d505349472d4d4c44534136352d45434453412d503235362d534841353132",
].joined()
private let appendixDPreHash = [
  "0f89ee1fcb7b0a4f7809d1267a029719004c5a5e5ec323a7c3523a20974f9a3f",
  "202f56fadba4cd9e8d654ab9f2e96dc5c795ea176fa20ede8d854c342f903533",
].joined()

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    ("", [appendixDPrefixAndLabel, "00", appendixDPreHash].joined()),
    ("0813061205162623", [appendixDPrefixAndLabel, "080813061205162623", appendixDPreHash].joined()),
  ])
func messageRepresentativeMatchesRFCAppendixD(contextHex: String, expectedHex: String) throws {
  let representative = try MLDSA65ECDSAP256SHA512.messageRepresentative(
    for: try bytes(hex: "00010203040506070809"), context: try bytes(hex: contextHex))
  #expect(representative == (try bytes(hex: expectedHex)))
}

// MARK: - Sign and verify

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signedMessageVerifies() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  try key.publicKey.verify(signature, for: message, context: context)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureFailsUnderADifferentContext() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try key.publicKey.verify(signature, for: message, context: Data("cerebryte.test.other".utf8))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureFailsForATamperedMessage() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  var tampered = message
  tampered[tampered.startIndex] ^= 0x01
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try key.publicKey.verify(signature, for: tampered, context: context)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureFailsWhenOnlyTheMLDSAHalfIsTampered() throws {
  let key = try SoftwareCompositeSigningKey()
  var signature = try key.signature(for: message, context: context)
  signature[signature.startIndex] ^= 0x01
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try key.publicKey.verify(signature, for: message, context: context)
  }
}

// Flipping the last byte changes s without touching the DER structure.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureFailsWhenOnlyTheECDSAHalfIsTampered() throws {
  let key = try SoftwareCompositeSigningKey()
  var signature = try key.signature(for: message, context: context)
  signature[signature.index(before: signature.endIndex)] ^= 0x01
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try key.publicKey.verify(signature, for: message, context: context)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func signatureFailsUnderAnotherKey() throws {
  let signature = try SoftwareCompositeSigningKey().signature(for: message, context: context)
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try SoftwareCompositeSigningKey().publicKey.verify(signature, for: message, context: context)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func contextOf255BytesIsAccepted() throws {
  let key = try SoftwareCompositeSigningKey()
  let longest = Data(repeating: 0x61, count: 255)
  try key.publicKey.verify(try key.signature(for: message, context: longest), for: message, context: longest)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func contextOver255BytesIsRefused() throws {
  let key = try SoftwareCompositeSigningKey()
  let tooLong = Data(repeating: 0x61, count: 256)
  let signature = try key.signature(for: message, context: context)
  #expect(throws: CompositeSignatureError.contextTooLong) {
    try key.signature(for: message, context: tooLong)
  }
  #expect(throws: CompositeSignatureError.contextTooLong) {
    try key.publicKey.verify(signature, for: message, context: tooLong)
  }
}

// MARK: - Malleability: signature bytes are not unique, so they must never be used as identifiers

@Test(.timeLimit(.minutes(1)), .diagRecorded) func highSMirrorOfAValidSignatureAlsoVerifies() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  let ecdsa = ecdsaHalf(of: signature)
  let mirrored = mldsaHalf(of: signature) + (try mirrorS(of: ecdsa))
  #expect(mirrored != signature)
  #expect(try isHighS(ecdsa) != isHighS(ecdsaHalf(of: mirrored)))
  try key.publicKey.verify(mirrored, for: message, context: context)
}

// RFC 10073 §9.2.2: halves of two signatures over the same message recombine into a third.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func halvesOfTwoSignaturesOverTheSameMessageRecombine() throws {
  let key = try SoftwareCompositeSigningKey()
  let first = try key.signature(for: message, context: context)
  let second = try key.signature(for: message, context: context)
  let recombined = mldsaHalf(of: first) + ecdsaHalf(of: second)
  #expect(recombined != first && recombined != second)
  try key.publicKey.verify(recombined, for: message, context: context)
}

// MARK: - Malformed signatures

@Test(.timeLimit(.minutes(1)), .diagRecorded) func truncatedOrOversizedSignaturesAreMalformed() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  let malformed = [
    Data(),
    mldsaHalf(of: signature),
    Data(signature.dropLast()),
    signature + [0x00],
    Data(signature.dropFirst()),
  ]
  for candidate in malformed {
    #expect(throws: CompositeSignatureError.malformedSignature) {
      try key.publicKey.verify(candidate, for: message, context: context)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func nonCanonicalECDSAEncodingsAreMalformed() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  let canonical = ecdsaHalf(of: signature)
  let raw = try P256.Signing.ECDSASignature(derRepresentation: canonical).rawRepresentation
  let r = minimalInteger(raw.prefix(32))
  let s = minimalInteger(raw.suffix(32))
  #expect(derSequence(r + s) == canonical, "test DER builder must reproduce the canonical encoding")

  let p384 = try P384.Signing.PrivateKey().signature(for: message).derRepresentation
  let malformed: [Data] = [
    Data([0x30, 0x81, UInt8(r.count + s.count)] + r + s),
    derSequence(nonMinimalInteger(raw.prefix(32)) + s),
    Data([0x31, UInt8(r.count + s.count)] + r + s),
    p384,
  ]
  for ecdsa in malformed {
    #expect(throws: CompositeSignatureError.malformedSignature) {
      try key.publicKey.verify(mldsaHalf(of: signature) + ecdsa, for: message, context: context)
    }
  }
}

// Canonical DER of a scalar outside [1, n − 1] parses; the ECDSA check must still refuse it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func outOfRangeECDSAScalarsAreRefused() throws {
  let key = try SoftwareCompositeSigningKey()
  let signature = try key.signature(for: message, context: context)
  let raw = try P256.Signing.ECDSASignature(derRepresentation: ecdsaHalf(of: signature)).rawRepresentation
  let r = minimalInteger(raw.prefix(32))
  let s = minimalInteger(raw.suffix(32))
  let zero = minimalInteger([UInt8](repeating: 0, count: 32))
  let order = minimalInteger(p256Order)
  let outOfRange = [
    derSequence(zero + s), derSequence(r + zero), derSequence(order + s), derSequence(r + order),
  ]
  for ecdsa in outOfRange {
    #expect(throws: CompositeSignatureError.invalidSignature) {
      try key.publicKey.verify(mldsaHalf(of: signature) + ecdsa, for: message, context: context)
    }
  }
}

// MARK: - Public keys

@Test(.timeLimit(.minutes(1)), .diagRecorded) func publicKeySerializationRoundTrips() throws {
  let key = try SoftwareCompositeSigningKey()
  let raw = key.publicKey.rawRepresentation
  #expect(raw.count == 2017)
  let parsed = try CompositePublicKey(rawRepresentation: raw)
  #expect(parsed.rawRepresentation == raw)
  try parsed.verify(try key.signature(for: message, context: context), for: message, context: context)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func malformedPublicKeysAreRefused() throws {
  let raw = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  let mldsa = Data(raw.prefix(1952))
  var offCurve = raw
  offCurve[offCurve.index(before: offCurve.endIndex)] ^= 0x01
  var hybridPointForm = raw
  hybridPointForm[hybridPointForm.startIndex + 1952] = 0x06
  let malformed: [Data] = [
    Data(),
    Data(raw.dropLast()),
    raw + [0x00],
    mldsa + P256.Signing.PrivateKey().publicKey.compressedRepresentation,
    mldsa + P384.Signing.PrivateKey().publicKey.x963Representation,
    Data(count: 1312) + P256.Signing.PrivateKey().publicKey.x963Representation,
    offCurve,
    hybridPointForm,
  ]
  for candidate in malformed {
    #expect(throws: CompositeSignatureError.malformedPublicKey) {
      try CompositePublicKey(rawRepresentation: candidate)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func privateKeyIsRedactedWhenPrintedOrReflected() throws {
  let key = try SoftwareCompositeSigningKey()
  #expect(String(describing: key) == "SoftwareCompositeSigningKey(redacted)")
  #expect(String(reflecting: key) == "SoftwareCompositeSigningKey(redacted)")
  #expect(Mirror(reflecting: key).children.isEmpty)
}

// MARK: - Helpers

private let message = Data("cerebryte composite signature test message".utf8)
private let context = Data("cerebryte.test".utf8)

/// ML-DSA-65 signatures are 3309 bytes (RFC 10073 §4.3); the DER ECDSA half follows.
func mldsaHalf(of signature: Data) -> Data { Data(signature.prefix(3309)) }
func ecdsaHalf(of signature: Data) -> Data { Data(signature.dropFirst(3309)) }

/// secp256r1 group order n (SEC 2 §2.4.2).
private let p256Order: [UInt8] = [
  0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84, 0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
]

private func orderMinus(_ value: some Collection<UInt8>) -> [UInt8] {
  var result = [UInt8](repeating: 0, count: 32)
  var borrow = 0
  for (index, byte) in zip(p256Order.indices, value).reversed() {
    let difference = Int(p256Order[index]) - Int(byte) - borrow
    result[index] = UInt8(truncatingIfNeeded: difference)
    borrow = difference < 0 ? 1 : 0
  }
  return result
}

/// (r, s) and (r, n − s) are both valid ECDSA signatures for the same message and key.
func mirrorS(of der: Data) throws -> Data {
  let raw = try P256.Signing.ECDSASignature(derRepresentation: der).rawRepresentation
  let mirrored = Data(raw.prefix(32)) + orderMinus(raw.suffix(32))
  return try P256.Signing.ECDSASignature(rawRepresentation: mirrored).derRepresentation
}

/// s is high when s > n − s, that is s > n / 2.
private func isHighS(_ der: Data) throws -> Bool {
  let s = Array(try P256.Signing.ECDSASignature(derRepresentation: der).rawRepresentation.suffix(32))
  return orderMinus(s).lexicographicallyPrecedes(s)
}

private func minimalInteger(_ value: some Collection<UInt8>) -> [UInt8] {
  var content = Array(value.drop { $0 == 0 })
  if content.first.map({ $0 >= 0x80 }) ?? true { content.insert(0x00, at: 0) }
  return [0x02, UInt8(content.count)] + content
}

private func nonMinimalInteger(_ value: some Collection<UInt8>) -> [UInt8] {
  let minimal = minimalInteger(value)
  return [0x02, minimal[1] + 1, 0x00] + minimal.dropFirst(2)
}

private func derSequence(_ content: [UInt8]) -> Data {
  Data([0x30, UInt8(content.count)] + content)
}

private func bytes(hex: String) throws -> Data {
  var result = Data()
  var index = hex.startIndex
  while index < hex.endIndex {
    let next = hex.index(index, offsetBy: 2)
    result.append(try #require(UInt8(hex[index..<next], radix: 16)))
    index = next
  }
  return result
}

private struct RFC10073Vector {
  let message: Data
  let context: Data
  let publicKey: Data
  let signature: Data
  let signatureWithContext: Data

  static func load() throws -> RFC10073Vector {
    let url = try #require(
      Bundle.module.url(
        forResource: "rfc10073-mldsa65-ecdsa-p256-sha512", withExtension: "json", subdirectory: "Resources"))
    let fields = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    func field(_ name: String) throws -> Data {
      try #require(fields[name].flatMap { Data(base64Encoded: $0) })
    }
    return RFC10073Vector(
      message: try field("m"), context: try field("ctx"), publicKey: try field("pk"),
      signature: try field("s"), signatureWithContext: try field("sWithContext"))
  }
}
