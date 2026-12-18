import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// Response vectors (spec/vectors/enrollment-response.json): responses as the device checks them, from the bundle,
// the served authority key and prekey, the claim it sent and its reply key.

@Test(.timeLimit(.minutes(1))) func responseVectorsCheckAsSpecified() throws {
  let mismatches = try ResponseVectorFile.load(ResponseVectorFile.name).mismatches()
  #expect(mismatches.isEmpty, "\(mismatches)")
}

/// Every reason a response can be refused for has a vector.
@Test(.timeLimit(.minutes(1))) func responseVectorsCoverEveryReason() throws {
  let expected = Set(try ResponseVectorFile.load(ResponseVectorFile.name).responses.map(\.expect))
  let reasons: [EnrollmentResponseRejection] = [
    .object(.expired), .signerMismatch, .body(.unknownField), .requestMismatch, .box(.unsealFailed),
    .box(.invalidSealedPayload),
    .invalidResponse, .idMismatch, .trustMismatch, .roster(.object(.invalidSignature)),
    .authorityNotVaultNode,
    .deviceNotListed, .consoleMismatch,
  ]
  for reason in reasons { #expect(expected.contains(reason.reason), "no vector for \(reason.reason)") }
}

@Test(.timeLimit(.minutes(1)), .enabled(if: writesVectors)) func writeResponseVectors() throws {
  try ResponseVectorGenerator().file().write(to: ResponseVectorFile.name)
}

struct ResponseVectorFile: EnrollmentVectorDocument {
  static let name = "enrollment-response.json"

  var description: String
  var now: Int64
  var bundle: String
  /// The authority's identity key, as the coordinator serves it.
  var served: String
  /// The authority's `enrollment-prekey`, base64.
  var authority: String
  /// The claim the device sent, base64.
  var claim: String
  /// The device's reply key: the request id it is named by, and its 32-byte X-Wing seed.
  var reply: VectorPrekey
  var responses: [ResponseCase]

  var manifest: ResponseVectorFile {
    var copy = self
    copy.bundle = ""
    copy.served = ""
    copy.authority = ""
    copy.claim = ""
    copy.reply = VectorPrekey(id: nullUUID, seed: "")
    for index in copy.responses.indices {
      copy.responses[index].response = ""
      copy.responses[index].rosterHashes = copy.responses[index].rosterHashes.map { _ in [] }
    }
    return copy
  }

  func mismatches() throws -> [String] {
    let clock = FixedClock(seconds: now)
    let authority = try AuthorityPrekey.check(
      decodeBase64(authority, "authority"), authorityKey: decodeBase64(served, "served"),
      bundle: EnrollmentBundle(parsing: bundle), clock: clock)
    let claim = try EncodedClaim(parsing: decodeBase64(claim, "claim")).claim
    let replyKey = try PrekeyPrivateKey(seed: decodeBase64(reply.seed, "reply seed"))
    guard reply.id == claim.requestID else { return ["reply: not named by the claim's request id"] }
    var found: [String] = []
    for vectorCase in responses {
      let response = try decodeBase64(vectorCase.response, vectorCase.name)
      var result = "accepted"
      var hashes: [String]?
      var id: String?
      do {
        let adoption = try EnrollmentAdoption.check(
          response, authority: authority, claim: claim, replyKey: replyKey, clock: clock)
        hashes = adoption.rosters.map { $0.contentHash.hex }
        id = adoption.id
      } catch {
        result = error.reason
      }
      if result != vectorCase.expect || hashes != vectorCase.rosterHashes || id != vectorCase.id {
        found.append("\(vectorCase.name): expected \(vectorCase.expect), got \(result)")
      }
    }
    return found
  }
}

struct ResponseCase: Codable {
  var name: String
  var description: String
  var response: String
  var expect: String
  /// For an accepted response: the id adopted, and each roster's content hash, hex, version 1 first.
  var id: String?
  var rosterHashes: [String]?

  enum CodingKeys: String, CodingKey {
    case name, description, response, expect, id
    case rosterHashes = "roster_hashes"
  }
}

struct ResponseVectorGenerator {
  func file() throws -> ResponseVectorFile {
    var fixture = try AdoptionFixture(minimal: true)
    let approval = try fixture.harness.approve(fixture.pending)
    let other = try AuthorityFixture.otherKey.get()
    let development = try AdoptionFixture(trust: .development).defaultTrust()
    var otherAnchor = try fixture.defaultTrust()
    otherAnchor.genesisAnchor?.vaultNodeKey = other.publicKey.rawRepresentation
    let listing = fixture.listing
    var software = listing
    software.identityKey.protection = AuthorityFixture.software
    let fleet = fixture.fleet
    // Refused before the box is opened, so the box holds nothing a response would.
    let unopened = Data("{}".utf8)
    fleet.clock.advance(by: -(3600 + 121))
    let expired = try fixture.response(plaintext: unopened)
    fleet.clock.advance(by: 3600 + 121)

    let cases: [(String, String, Data, String)] = [
      ("approved", "The authority's response to an approved request.", approval.response, "accepted"),
      (
        "another-key", "Signed under the authority's id by another key.",
        try fixture.response(key: other, plaintext: unopened), "response_signer_mismatch"
      ),
      (
        "another-signer", "Signed by another node, with its own key.",
        try fixture.response(signer: .rosterKey(Fleet.mac), key: fleet.key(Fleet.mac), plaintext: unopened),
        "response_signer_mismatch"
      ),
      (
        "presence-signed", "One identity signature only.",
        try fixture.response(presence: fleet.consolePresenceKey, plaintext: unopened),
        "response_signer_mismatch"
      ),
      ("expired", "Issued an hour and more than the tolerance before now.", expired, "expired"),
      (
        "unknown-body-field", "The body is strict.",
        try unknownField(fixture), "unknown_field"
      ),
      (
        "another-request", "Names another request id.",
        try fixture.response(requestID: SignedObjectHeader.newUniqueID(), plaintext: unopened),
        "request_mismatch"
      ),
      (
        "another-claim", "Names this request but another claim hash.",
        try fixture.response(requestHash: Data(repeating: 0, count: 32), plaintext: unopened),
        "request_mismatch"
      ),
      (
        "sealed-to-another-key", "The box is sealed to another reply key under this request's name.",
        try fixture.response(plaintext: unopened, sealedTo: PrekeyPrivateKey().publicKeyRepresentation),
        "payload_unseal_failed"
      ),
      (
        "two-recipients", "The box is sealed to a second recipient as well as the reply key.",
        try fixture.response(plaintext: unopened, alsoTo: AuthorityFixture.strayRecipient()),
        "invalid_sealed_payload"
      ),
      (
        "not-a-response", "The sealed plaintext is not a response.",
        try fixture.response(plaintext: Data("{}".utf8)), "invalid_response"
      ),
      ("no-rosters", "No chain.", try fixture.response(rosters: []), "invalid_response"),
      ("another-id", "Assigns another id.", try fixture.response(id: "mac-10"), "id_mismatch"),
      (
        "development-trust", "Development trust from a vault node.", try fixture.response(trust: development),
        "trust_mismatch"
      ),
      (
        "unanchored-chain", "The trust's vault key did not sign the genesis roster.",
        try fixture.response(trust: otherAnchor), "invalid_signature"
      ),
      (
        "software-listing", "The head lists the device's key as software-held.",
        try fixture.response(rosters: fixture.chain { $0.identities.append(software) }), "device_not_listed"
      ),
      (
        "not-listed", "The head does not list the device.",
        try fixture.response(rosters: [fixture.genesis.encoded]), "device_not_listed"
      ),
      (
        "responder-not-vault-node", "The head names another vault node.",
        try fixture.response(
          rosters: fixture.chain { document in
            document.identities.append(listing)
            document.vaultNodes = [AuthorityFixture.deviceID]
          }), "authority_not_vault_node"
      ),
      (
        "responder-rekeyed", "The head lists the authority's id as a vault node with another identity key.",
        try fixture.response(rosters: fixture.chainRekeyingTheVaultNode()), "authority_not_vault_node"
      ),
      (
        "another-console", "The device was added under another console's presence signature.",
        try fixture.response(rosters: fixture.chainUnderAnotherConsole()), "console_mismatch"
      ),
      (
        "replaced-console-key",
        "The device was added under the same console id holding another presence key.",
        try fixture.response(rosters: fixture.chainUnderAReplacedConsoleKey()), "console_mismatch"
      ),
    ]
    let hashes = [fixture.genesis.contentHash.hex, approval.roster.contentHash.hex]
    return ResponseVectorFile(
      description:
        "Enrollment responses as the device checks them (docs/spec/enrollment.md, \"Adoption\"). Check the authority object and served key against the bundle at now, parse the claim, derive the reply key from its seed (named by the claim's request id), then check each response at now. Expect accepted, with the id and the content hash of each roster adopted, or a refusal reason. Keys are throwaway.",
      now: fleet.clock.unixSeconds, bundle: fixture.bundle.line,
      served: fixture.harness.authorityKey.rawRepresentation.base64EncodedString(),
      authority: fixture.harness.prekeyObject.base64EncodedString(),
      claim: try fixture.sentClaim().encoded.base64EncodedString(),
      reply: VectorPrekey(id: fixture.pending.requestID, seed: fixture.replyKey.seed.base64EncodedString()),
      responses: cases.map { name, description, response, expect in
        ResponseCase(
          name: name, description: description, response: response.base64EncodedString(), expect: expect,
          id: expect == "accepted" ? AuthorityFixture.deviceID : nil,
          rosterHashes: expect == "accepted" ? hashes : nil)
      })
  }

  /// A response whose body has a member the model does not define.
  private func unknownField(_ fixture: AdoptionFixture) throws -> Data {
    let signer = AuthorityHarness.signer(fixture.fleet)
    let issued = fixture.fleet.clock.unixSeconds
    let body = Data(
      #"{"request_id":"\#(fixture.pending.requestID.uuidString)","request_hash":"","sealed":"","next":1}"#
        .utf8)
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .enrollmentResponse,
      fleetID: Fleet.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued,
      expiresAt: issued + 3600, epoch: 1, rosterVersion: 2, signer: signer.reference,
      audience: EnrollmentResponse.audience)
    return try SignedObject.sign(
      header: header, body: body, signers: [.identity(signer.reference, signer.identityKey)]
    ).encoded
  }
}
