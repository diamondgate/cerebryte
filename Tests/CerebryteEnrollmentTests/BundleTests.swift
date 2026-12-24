import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteEnrollment

// MARK: - Tokens

@Test(.timeLimit(.minutes(1))) func aTokenIs128RandomBitsKnownPubliclyByAHashPrefix() throws {
  let token = EnrollmentToken()
  #expect(token.bytes.count == 16)
  #expect(token.bytes != EnrollmentToken().bytes)
  let expected = Data(
    SHA256.hash(data: Data([29]) + Data("cerebryte/v1/enrollment/token".utf8) + token.bytes))
  #expect(token.hash == expected)
  #expect(withUnsafeBytes(of: token.id.uuid) { Data($0) } == expected.prefix(16))
  #expect(EnrollmentToken.lifetime == 600)
}

/// A random roster id is 16 characters, each one of the 32 digits and lowercase letters but i, l, o and u: a token
/// the roster takes. Every one of the 32 is drawn.
@Test(.timeLimit(.minutes(1))) func aRandomIDIsSixteenOfThirtyTwoCharacters() {
  #expect(EnrollmentGrant.randomIDLength == 16)
  #expect(String(EnrollmentGrant.randomIDAlphabet) == "0123456789abcdefghjkmnpqrstvwxyz")
  let ids = (0..<2_000).map { _ in EnrollmentGrant.randomID() }
  let malformed = ids.first { id in
    id.count != 16 || !id.allSatisfy(EnrollmentGrant.randomIDAlphabet.contains) || !Token.isValid(id)
  }
  #expect(malformed == nil)
  #expect(Set(ids.joined()) == Set(EnrollmentGrant.randomIDAlphabet))
}

/// 2,000 random ids hold no repeat. This shows only that ids do not repeat, not that their generator is secure.
@Test(.timeLimit(.minutes(1))) func randomIDsDoNotRepeat() {
  let ids = (0..<2_000).map { _ in EnrollmentGrant.randomID() }
  #expect(Set(ids).count == ids.count)
}

@Test(.timeLimit(.minutes(1))) func tokensAndBundlesNeverPrintTheToken() throws {
  let fixture = try AuthorityFixture()
  let bundle = try fixture.bundle()
  let secret = Base64URL.encode(fixture.token.bytes)
  for text in [
    "\(fixture.token)", String(reflecting: fixture.token), "\(bundle)", String(reflecting: bundle),
    dumped(fixture.token), dumped(bundle),
  ] {
    #expect(!text.contains(secret))
    #expect(text.contains("redacted"))
  }
}

private func dumped(_ value: some Any) -> String {
  var text = ""
  dump(value, to: &text)
  return text
}

// MARK: - Bundles

@Test(.timeLimit(.minutes(1))) func aBundleIsOneLineThatParsesBackToItsFields() throws {
  let fixture = try AuthorityFixture()
  let bundle = try fixture.bundle()
  let fields = bundle.line.split(separator: ":", maxSplits: 5).map(String.init)
  #expect(fields.count == 6)
  #expect(fields[0] == "cerebryte-enroll" && fields[1] == "1.0")
  #expect(fields[2] == Fleet.fleetID.uuidString.lowercased())
  #expect(fields[3].count == 43 && fields[4].count == 22 && fields[5] == "127.0.0.1:7600")
  #expect(!bundle.line.contains { $0.isWhitespace })

  let parsed = try EnrollmentBundle(parsing: bundle.line)
  #expect(parsed.line == bundle.line)
  #expect(parsed.fleetID == Fleet.fleetID && parsed.protocolVersion == .current)
  #expect(parsed.authorityKeyHash == Data(SHA256.hash(data: fixture.key.publicKey.rawRepresentation)))
  #expect(parsed.token.hash == fixture.token.hash)
  #expect(parsed.addressHint == "127.0.0.1:7600")
}

@Test(.timeLimit(.minutes(1))) func theAddressHintMustBeAToken() throws {
  let fixture = try AuthorityFixture()
  for hint in ["", "has space", "caf\u{E9}", String(repeating: "a", count: 256)] {
    #expect(throws: EnrollmentBundleError.invalidBundle) {
      try EnrollmentBundle(
        fleetID: Fleet.fleetID, authorityKey: fixture.key.publicKey, token: fixture.token, addressHint: hint)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func bundleParsingIsStrict() throws {
  let line = try AuthorityFixture().bundle().line
  let fields = line.split(separator: ":", maxSplits: 5).map(String.init)
  func with(_ index: Int, _ value: String) -> String {
    var copy = fields
    copy[index] = value
    return copy.joined(separator: ":")
  }
  let invalid = [
    "", line + "\n", " " + line, line + " ", with(0, "cerebryte-enroll"), with(0, "CEREBRYTE-ENROLL"),
    with(1, "1"), with(1, "1.0.0"), with(1, "01.0"), with(1, "1.00"), with(1, "+1.0"), with(1, "1.-0"),
    with(2, fields[2].uppercased()), with(2, String(fields[2].dropLast())), with(2, "not-a-uuid"),
    with(3, String(fields[3].dropLast())), with(3, fields[3] + "A"), with(3, fields[3] + "="),
    with(3, fields[3].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")),
    with(4, String(fields[4].dropLast())), with(4, fields[4] + "AA"), with(4, fields[4] + "=="),
    with(5, ""), with(5, "a b"),
    fields.prefix(5).joined(separator: ":"),
  ]
  for text in invalid where text != line {
    #expect(throws: EnrollmentBundleError.invalidBundle, "\(text.debugDescription)") {
      try EnrollmentBundle(parsing: text)
    }
  }
  // The last base64url character of a 32- or 16-byte value carries unused bits, which must be zero.
  // Canonical last characters sit at alphabet positions with the unused bits clear; the next one sets one.
  let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
  for index in [3, 4] {
    let field = fields[index]
    let position = try #require(field.last.flatMap { alphabet.firstIndex(of: $0) })
    let other = String(field.dropLast()) + String(alphabet[position + 1])
    #expect(throws: EnrollmentBundleError.invalidBundle) { try EnrollmentBundle(parsing: with(index, other)) }
  }
  for version in ["0.9", "1.1", "2.0", "0.0"] {
    #expect(throws: EnrollmentBundleError.unsupportedProtocolVersion) {
      try EnrollmentBundle(parsing: with(1, version))
    }
  }
  // An address hint may itself hold colons.
  #expect(try EnrollmentBundle(parsing: with(5, "[::1]:7600")).addressHint == "[::1]:7600")
}

/// Random edits to a valid bundle never trap, and anything that still parses is canonical: it writes back the same
/// line.
@Test(.timeLimit(.minutes(1))) func editedBundlesParseCanonicallyOrNotAtAll() throws {
  let line = Array(try AuthorityFixture().bundle().line.utf8)
  var generator = SystemRandomNumberGenerator()
  for _ in 0..<2000 {
    var bytes = line
    let index = Int.random(in: 0..<bytes.count, using: &generator)
    switch Int.random(in: 0..<3, using: &generator) {
    case 0: bytes[index] = UInt8.random(in: 0x20...0x7E, using: &generator)
    case 1: bytes.remove(at: index)
    default: bytes.insert(UInt8.random(in: 0...0xFF, using: &generator), at: index)
    }
    let text = String(decoding: bytes, as: UTF8.self)
    if let parsed = try? EnrollmentBundle(parsing: text) { #expect(parsed.line == text) }
  }
}

@Test(.timeLimit(.minutes(1))) func bundleReasonsAreStable() {
  #expect(
    EnrollmentBundleError.allCases.map(\.rawValue) == ["invalid_bundle", "unsupported_protocol_version"])
}
