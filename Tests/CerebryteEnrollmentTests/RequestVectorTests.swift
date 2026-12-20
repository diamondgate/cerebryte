import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// Request vectors (spec/vectors/enrollment-request.json): bundles, the authority's prekey as a device checks it, and
// requests as the authority checks them.

@Test(.timeLimit(.minutes(1)), .diagRecorded) func requestVectorsCheckAsSpecified() throws {
  let mismatches = try RequestVectorFile.load(RequestVectorFile.name).mismatches()
  #expect(mismatches.isEmpty, "\(mismatches)")
}

/// Every reason the device's and the authority's checks can reach from the wire has a vector.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func requestVectorsCoverEveryReachableReason() throws {
  let file = try RequestVectorFile.load(RequestVectorFile.name)
  let expected = Set(
    file.bundles.map(\.expect) + file.authorityPrekeys.map(\.expect) + file.requests.map(\.expect))
  let reasons =
    EnrollmentBundleError.allCases.map(\.rawValue)
    + [
      AuthorityRejection.authorityKeyMismatch, .signersNotAuthorized, .invalidPublicKey, .invalidConsole,
      .body(.unknownField), .object(.wrongFleet), .object(.wrongAudience), .object(.unexpectedObjectType),
      .object(.expired), .object(.lifetimeTooLong),
    ].map(\.reason)
    + [
      EnrollmentRequestRejection.invalidRequest, .box(.unsealFailed), .box(.invalidSealedPayload),
      .tokenMismatch,
      .requestMismatch,
      .grantMismatch, .invalidKey, .invalidProof,
    ].map(\.reason)
  for reason in reasons { #expect(expected.contains(reason), "no vector for \(reason)") }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, .enabled(if: writesVectors)) func writeRequestVectors() throws {
  var generator = try RequestVectorGenerator()
  try generator.file().write(to: RequestVectorFile.name)
}

// MARK: - File format

struct RequestVectorFile: EnrollmentVectorDocument {
  static let name = "enrollment-request.json"

  var description: String
  var authority: VectorAuthority
  /// The bundle the authority's prekey is checked against and every request is made under.
  var bundle: String
  var token: VectorToken
  /// What the authority's token binds, for the request cases.
  var grant: VectorGrant
  /// The identity key of the identity the grant supersedes, as the authority's roster lists it.
  var supersededKey: String
  var objects: [String: String]
  var bundles: [BundleCase]
  var authorityPrekeys: [AuthorityPrekeyCase]
  var requests: [RequestCase]

  enum CodingKeys: String, CodingKey {
    case description, authority, bundle, token, grant
    case supersededKey = "superseded_identity"
    case objects, bundles
    case authorityPrekeys = "authority_prekeys"
    case requests
  }

  var manifest: RequestVectorFile {
    var copy = self
    copy.authority.identityKey = ""
    copy.authority.prekey = VectorPrekey(id: nullUUID, seed: "")
    copy.bundle = ""
    copy.token = VectorToken(value: "", hash: "", id: nullUUID)
    copy.supersededKey = ""
    copy.objects = [:]
    for index in copy.bundles.indices {
      copy.bundles[index].line = ""
      copy.bundles[index].authorityKeyHash = nil
      copy.bundles[index].token = nil
    }
    for index in copy.authorityPrekeys.indices { copy.authorityPrekeys[index].authorityKey = "" }
    for index in copy.requests.indices { copy.requests[index].claimHash = nil }
    return copy
  }

  func object(_ name: String) throws -> Data {
    guard let value = objects[name] else { throw VectorError(description: "no object \(name)") }
    return try decodeBase64(value, name)
  }

  func mismatches() throws -> [String] {
    var found = tokenMismatches()
    found += bundles.compactMap(\.mismatch)
    let clock = FixedClock(seconds: authority.now)
    let bundle = try EnrollmentBundle(parsing: bundle)
    for vectorCase in authorityPrekeys {
      var result = "accepted"
      let encoded = try object(vectorCase.object)
      let served = try decodeBase64(vectorCase.authorityKey, "key")
      do {
        _ = try AuthorityPrekey.check(encoded, authorityKey: served, bundle: bundle, clock: clock)
      } catch {
        result = error.reason
      }
      if result != vectorCase.expect {
        found.append("\(vectorCase.name): expected \(vectorCase.expect), got \(result)")
      }
    }
    found += try requestMismatches()
    return found
  }

  private func tokenMismatches() -> [String] {
    guard let bytes = Base64URL.decode(token.value), let parsed = EnrollmentToken(bytes: bytes) else {
      return ["token: not a token"]
    }
    return parsed.hash.hex == token.hash && parsed.id == token.id ? [] : ["token: hash or id differs"]
  }

  private func requestMismatches() throws -> [String] {
    let key = try PrekeyPrivateKey(seed: decodeBase64(authority.prekey.seed, "prekey seed"))
    guard
      let identity = AuthorityIdentity(
        fleetID: authority.fleetID, signer: .rosterKey(authority.signer),
        identityKey: try CompositePublicKey(
          rawRepresentation: decodeBase64(authority.identityKey, "authority key")),
        minimumSuite: SignatureSuite(rawValue: authority.minimumSuite))
    else { throw VectorError(description: "authority") }
    let supersededKey = try CompositePublicKey(
      rawRepresentation: decodeBase64(supersededKey, "superseded key"))
    let tokenHash = try decodeHex(token.hash, "token hash")
    var found: [String] = []
    for vectorCase in requests {
      var result = "accepted"
      var claimHash: String?
      var replacement: String?
      var spends: Bool?
      let encoded = try object(vectorCase.envelope)
      do {
        let received = try ReceivedEnrollment.check(
          try EnrollmentEnvelope(parsing: encoded),
          tokenHash: tokenHash, grant: grant.grant, authority: identity,
          supersededKey: supersededKey, privateKey: { $0 == authority.prekey.id ? key : nil })
        claimHash = received.claim.hash.hex
        replacement = received.replacement?.rawValue
      } catch {
        result = error.reason
        spends = error.spendsToken
      }
      if result != vectorCase.expect || claimHash != vectorCase.claimHash
        || replacement != vectorCase.replacement
        || spends != vectorCase.spendsToken
      {
        found.append("\(vectorCase.name): expected \(vectorCase.expect), got \(result)")
      }
    }
    return found
  }
}

struct VectorAuthority: Codable {
  var fleetID: UUID
  var now: Int64
  /// The vault node's roster id.
  var signer: String
  var identityKey: String
  /// The authority's enrollment prekey: its id and 32-byte X-Wing seed.
  var prekey: VectorPrekey
  var minimumSuite: UInt16

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case now, signer
    case identityKey = "identity"
    case prekey
    case minimumSuite = "minimum_suite"
  }
}

struct VectorPrekey: Codable {
  var id: UUID
  var seed: String
}

struct VectorToken: Codable {
  /// The token itself: unpadded base64url, as in a bundle.
  var value: String
  var hash: String
  var id: UUID
}

struct VectorGrant: Codable {
  var kind: String
  var id: String
  var supersedes: String?

  var grant: EnrollmentGrant {
    EnrollmentGrant(
      kind: IdentityKind(rawValue: kind) ?? .agent, id: id, owner: "operator", deviceClass: "mac",
      supersedes: supersedes)
  }
}

struct BundleCase: Codable {
  var name: String
  var description: String
  var line: String
  var expect: String
  var fleetID: UUID?
  var authorityKeyHash: String?
  /// The token's public id.
  var token: BundleToken?
  var addressHint: String?

  enum CodingKeys: String, CodingKey {
    case name, description, line, expect
    case fleetID = "fleet_id"
    case authorityKeyHash = "signer_hash"
    case token
    case addressHint = "address_hint"
  }

  var mismatch: String? {
    do {
      let bundle = try EnrollmentBundle(parsing: line)
      guard expect == "accepted", bundle.fleetID == fleetID, bundle.authorityKeyHash.hex == authorityKeyHash,
        bundle.token.id == token?.id, bundle.addressHint == addressHint
      else {
        return "\(name): expected \(expect), got accepted with other fields"
      }
      return nil
    } catch {
      return error.rawValue == expect ? nil : "\(name): expected \(expect), got \(error.rawValue)"
    }
  }
}

struct BundleToken: Codable {
  var id: UUID
}

struct AuthorityPrekeyCase: Codable {
  var name: String
  var description: String
  var object: String
  /// The identity key the router served beside the prekey.
  var authorityKey: String
  var expect: String

  enum CodingKeys: String, CodingKey {
    case name, description, object
    case authorityKey = "served"
    case expect
  }
}

struct RequestCase: Codable {
  var name: String
  var description: String
  var envelope: String
  var expect: String
  /// For a refusal: whether it spends the token.
  var spendsToken: Bool?
  /// For an accepted request: SHA-256 of the claim, hex.
  var claimHash: String?
  var replacement: String?

  enum CodingKeys: String, CodingKey {
    case name, description, envelope, expect
    case spendsToken = "spends_token"
    case claimHash = "claim_hash"
    case replacement
  }
}

// MARK: - Generator

/// Builds the request vectors with throwaway keys. Only the authority's prekey seed is private, and only for these
/// vectors.
struct RequestVectorGenerator {
  let fixture: AuthorityFixture
  let prekeyObject: Data
  let prekeyID: UUID
  var objects: [String: String] = [:]

  init() throws {
    fixture = try AuthorityFixture()
    prekeyObject = fixture.prekeyEncoded
    prekeyID = fixture.prekeyID
  }

  mutating func file() throws -> RequestVectorFile {
    let bundle = try fixture.bundle()
    return RequestVectorFile(
      description:
        "Enrollment bundles, the authority's enrollment-prekey as a device checks it against the bundle, and requests as the authority checks them (docs/spec/enrollment.md).",
      authority: VectorAuthority(
        fleetID: Fleet.fleetID, now: fixture.now, signer: Fleet.vault,
        identityKey: fixture.key.publicKey.rawRepresentation.base64EncodedString(),
        prekey: VectorPrekey(id: prekeyID, seed: fixture.prekey.seed.base64EncodedString()), minimumSuite: 1),
      bundle: bundle.line,
      token: VectorToken(
        value: Base64URL.encode(fixture.token.bytes), hash: fixture.token.hash.hex, id: fixture.token.id),
      grant: VectorGrant(kind: "node", id: AuthorityFixture.deviceID, supersedes: Fleet.mac),
      supersededKey: fixture.fleet.key(Fleet.mac).publicKey.rawRepresentation.base64EncodedString(),
      objects: [:], bundles: try bundleCases(bundle), authorityPrekeys: try authorityPrekeyCases(),
      requests: try requestCases()
    ).with(objects: objects)
  }

  private func bundleCases(_ bundle: EnrollmentBundle) throws -> [BundleCase] {
    let fields = bundle.line.split(separator: ":", maxSplits: 5).map(String.init)
    func with(_ index: Int, _ value: String) -> String {
      var copy = fields
      copy[index] = value
      return copy.joined(separator: ":")
    }
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    guard let last = fields[3].last.flatMap({ alphabet.firstIndex(of: $0) }) else {
      throw VectorError(description: "key hash")
    }
    func accepted(_ name: String, _ description: String, _ line: String, hint: String) -> BundleCase {
      BundleCase(
        name: name, description: description, line: line, expect: "accepted", fleetID: Fleet.fleetID,
        authorityKeyHash: bundle.authorityKeyHash.hex, token: BundleToken(id: fixture.token.id),
        addressHint: hint)
    }
    func refused(_ name: String, _ description: String, _ line: String, _ reason: EnrollmentBundleError)
      -> BundleCase
    {
      BundleCase(name: name, description: description, line: line, expect: reason.rawValue)
    }
    return [
      accepted("valid", "The bundle as the authority writes it.", bundle.line, hint: "127.0.0.1:7600"),
      accepted(
        "hint-with-colons", "The address hint is the rest of the line and may hold colons.",
        with(5, "[::1]:7600"), hint: "[::1]:7600"),
      refused(
        "uppercase-fleet-id", "The fleet id must be lowercase.", with(2, fields[2].uppercased()),
        .invalidBundle),
      refused("padded-token", "Base64url is unpadded.", with(4, fields[4] + "=="), .invalidBundle),
      refused(
        "hash-unused-bits", "The key hash's last character sets bits the 32 bytes do not use.",
        with(3, String(fields[3].dropLast()) + String(alphabet[last + 1])), .invalidBundle),
      refused("short-token", "A token is 16 bytes.", with(4, String(fields[4].prefix(20))), .invalidBundle),
      refused("trailing-newline", "Nothing follows the address hint.", bundle.line + "\n", .invalidBundle),
      refused("leading-zero-version", "Versions are canonical decimal.", with(1, "01.0"), .invalidBundle),
      refused("missing-hint", "Six fields.", fields.prefix(5).joined(separator: ":"), .invalidBundle),
      refused("empty-hint", "The address hint is a token.", with(5, ""), .invalidBundle),
      refused(
        "newer-minor", "Only the current and previous minor versions are accepted.", with(1, "1.1"),
        .unsupportedProtocolVersion),
      refused("other-major", "Another major version.", with(1, "2.0"), .unsupportedProtocolVersion),
    ]
  }

  private mutating func authorityPrekeyCases() throws -> [AuthorityPrekeyCase] {
    let served = fixture.key.publicKey.rawRepresentation.base64EncodedString()
    let other = try AuthorityFixture.otherKey.get()
    let xwing = fixture.prekey.publicKeyRepresentation
    let console = fixture.fleet.consolePresenceKey.publicKey.rawRepresentation
    var unreduced = xwing
    unreduced[0] = 0xFF
    unreduced[1] = 0xFF
    func body(_ key: Data = xwing, console id: String? = Fleet.console, _ consoleKey: Data? = console) throws
      -> Data
    {
      try JSONEncoder().encode(
        EnrollmentPrekeyBody(publicKey: key, console: id, consolePresenceKey: consoleKey))
    }
    let now = fixture.now
    let cases: [(String, String, Data, String, String)] = [
      ("valid", "A vault node's prekey, with the approving console.", prekeyObject, served, "accepted"),
      (
        "development-signer", "The bundle's key may sign as the development key, with no console.",
        try fixture.prekeyObject(signer: .developmentKey, body: body(console: nil, nil)), served, "accepted"
      ),
      (
        "served-identity-not-bundles", "Another key served and signing: it does not hash to the bundle's.",
        try fixture.prekeyObject(signingKey: other), other.publicKey.rawRepresentation.base64EncodedString(),
        AuthorityRejection.authorityKeyMismatch.reason
      ),
      (
        "signed-by-another-signer", "The bundle's key served, but another key signed.",
        try fixture.prekeyObject(signingKey: other), served, AuthorityRejection.authorityKeyMismatch.reason
      ),
      ("wrong-fleet", "", try fixture.prekeyObject(fleetID: Fleet.otherFleetID), served, "wrong_fleet"),
      ("wrong-audience", "", try fixture.prekeyObject(audience: "fleet"), served, "wrong_audience"),
      (
        "job-sealing-type", "A `prekey` is not an `enrollment-prekey`.",
        try fixture.prekeyObject(type: .prekey), served, "unexpected_object_type"
      ),
      ("expired", "", try fixture.prekeyObject(issuedAt: now - 3721, lifetime: 3600), served, "expired"),
      ("lifetime-too-long", "", try fixture.prekeyObject(lifetime: 172_801), served, "lifetime_too_long"),
      (
        "presence-signature", "One identity signature only.",
        try fixture.prekeyObject(presence: fixture.fleet.consolePresenceKey), served, "signers_not_authorized"
      ),
      (
        "no-console", "A vault node names its console.",
        try fixture.prekeyObject(body: body(console: nil, nil)), served, "invalid_console"
      ),
      (
        "development-with-console", "The development key has no console.",
        try fixture.prekeyObject(signer: .developmentKey, body: body()), served, "invalid_console"
      ),
      (
        "not-xwing", "An identity key where the X-Wing key belongs.",
        try fixture.prekeyObject(body: body(fixture.key.publicKey.rawRepresentation)), served,
        "invalid_public_key"
      ),
      (
        "console-equals-signer", "",
        try fixture.prekeyObject(body: body(console: Fleet.console, fixture.key.publicKey.rawRepresentation)),
        served,
        "invalid_console"
      ),
      (
        "unreduced-xwing", "HPKE will not encapsulate to it.",
        try fixture.prekeyObject(body: body(unreduced)), served, "invalid_public_key"
      ),
      (
        "unknown-field", "",
        try fixture.prekeyObject(
          body: Data(#"{"public_key":"\#(xwing.base64EncodedString())","next":1}"#.utf8)), served,
        "unknown_field"
      ),
    ]
    return cases.map { name, description, object, key, expect in
      objects["served-\(name)"] = object.base64EncodedString()
      return AuthorityPrekeyCase(
        name: name, description: description, object: "served-\(name)", authorityKey: key, expect: expect)
    }
  }

  private mutating func requestCases() throws -> [RequestCase] {
    let oldKey = fixture.fleet.key(Fleet.mac)
    let device = try AuthorityFixture.deviceKey.get()
    let other = try AuthorityFixture.otherKey.get()
    let unproven = try fixture.pending()
    let proven = try fixture.pending(superseding: (Fleet.mac, oldKey))
    let mismatchedID = try fixture.claim(requestID: SignedObjectHeader.newUniqueID())
    let superseding = try fixture.claim(supersedes: Fleet.mac)
    var unreduced = try PrekeyPrivateKey().publicKeyRepresentation
    unreduced[0] = 0xFF
    unreduced[1] = 0xFF
    let trailing = try fixture.envelope(fixture.request(fixture.claim()))
    let garbled = try fixture.request(fixture.claim())
    let garbledBox = try SealedBox.seal(
      garbled.encoded.dropLast(), to: [fixture.verifiedAuthority().recipient],
      binding: EnrollmentEnvelope.binding(
        fleetID: Fleet.fleetID, id: AuthorityFixture.deviceID, requestID: garbled.claim.claim.requestID))

    func accepted(_ name: String, _ description: String, _ pending: PendingEnrollment, _ replacement: String)
      -> (String, String, Data, String, String?)
    {
      (name, description, pending.envelope.encoded, "accepted", replacement)
    }
    let cases: [(String, String, Data, String, String?)] = [
      accepted(
        "valid", "A device's request; the old identity's key did not sign it.", unproven,
        "old_key_unavailable"),
      accepted(
        "proven-replacement", "The superseded identity's key signed it too.", proven, "proven_by_old_key"),
      (
        "other-bundle", "The request holds another token than the one the envelope names.",
        try fixture.pending(bundle: fixture.bundle(token: EnrollmentToken())).envelope.encoded,
        "token_mismatch", nil
      ),
      (
        "other-identity", "Sealed as another identity's request, so it does not open under this token's.",
        try fixture.envelope(fixture.request(fixture.claim(id: "mac-10")), id: "mac-10").encoded,
        "payload_unseal_failed", nil
      ),
      (
        "two-recipients", "The box is sealed to a second recipient as well as the authority.",
        try fixture.envelope(fixture.request(fixture.claim()), alsoTo: AuthorityFixture.strayRecipient())
          .encoded,
        "invalid_sealed_payload", nil
      ),
      ("trailing-byte", "Nothing follows the box.", trailing.encoded + [0], "invalid_request", nil),
      (
        "garbled-request", "The sealed request does not parse.",
        EnrollmentEnvelope(
          tokenID: fixture.token.id, requestID: garbled.claim.claim.requestID, box: garbledBox
        )
        .encoded,
        "invalid_request", nil
      ),
      (
        "other-request-id", "The claim names another request than the envelope.",
        try fixture.envelope(fixture.request(mismatchedID), requestID: SignedObjectHeader.newUniqueID())
          .encoded,
        "request_mismatch", nil
      ),
      (
        "other-kind", "The token binds a node.",
        try fixture.envelope(fixture.request(fixture.claim(kind: .agent))).encoded,
        "grant_mismatch", nil
      ),
      (
        "unreduced-reply", "No box can be sealed to the reply key.",
        try fixture.envelope(fixture.request(fixture.claim(replyKey: unreduced))).encoded, "invalid_key", nil
      ),
      (
        "proof-by-another-signer", "The identity proof is not by the identity key.",
        try fixture.envelope(
          fixture.request(
            superseding, identityProof: ProofOfPossession.sign(.identity, of: superseding.claim, with: other))
        ).encoded, "invalid_proof", nil
      ),
      (
        "old-proof-by-another-signer", "The superseded identity's proof is by another node's key.",
        try fixture.envelope(
          fixture.request(
            superseding,
            identityProof: ProofOfPossession.sign(.identity, of: superseding.claim, with: device),
            supersededProof: ProofOfPossession.sign(
              .superseded, of: superseding.claim, with: fixture.fleet.key(Fleet.otherMac))
          )
        ).encoded, "invalid_proof", nil
      ),
    ]
    let received = try cases.map { name, description, envelope, expect, replacement throws -> RequestCase in
      objects["request-\(name)"] = envelope.base64EncodedString()
      var spends: Bool?
      var claimHash: String?
      do {
        claimHash = try fixture.check(
          EnrollmentEnvelope(parsing: envelope), grant: AuthorityFixture.grant(supersedes: Fleet.mac),
          supersededKey: oldKey.publicKey
        ).claim.hash.hex
      } catch let error as EnrollmentRequestRejection {
        spends = error.spendsToken
      }
      return RequestCase(
        name: name, description: description, envelope: "request-\(name)", expect: expect,
        spendsToken: spends,
        claimHash: claimHash, replacement: replacement)
    }
    return received
  }
}

extension RequestVectorFile {
  func with(objects: [String: String]) -> RequestVectorFile {
    var copy = self
    copy.objects = objects
    return copy
  }
}
