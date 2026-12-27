import CerebryteProtocol
import Foundation
import Testing

// Prekey vectors (spec/vectors/prekey.json): a submitter at roster version 2, epoch 2. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func prekeyVectorsVerifyAsSpecified() throws {
  #expect(try PrekeyVectorFile.load().mismatches() == [])
}

/// Every prekey reason a vector can reach has one.
@Test(.timeLimit(.minutes(1))) func prekeyVectorsCoverEveryReachableRejection() throws {
  let expected = Set(try PrekeyVectorFile.load().cases.flatMap { $0.steps.map(\.expect) })
  let reasons: [PrekeyRejection] = [
    .signersNotAuthorized, .invalidPublicKey, .body(.unknownField), .body(.duplicateMemberName),
    .object(.lifetimeTooLong), .object(.expired), .object(.notYetValid), .object(.staleEpoch),
    .object(.wrongAudience), .object(.wrongFleet), .object(.unexpectedObjectType), .object(.rosterStale),
    .object(.developmentSignerNotAccepted),
  ]
  for reason in reasons { #expect(expected.contains(reason.reason), "no vector for \(reason.reason)") }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writePrekeyVectors() throws {
  try writeVectors(try PrekeyVectorGenerator().file(), to: PrekeyVectorFile.url)
}

// MARK: - File format

struct PrekeyVectorFile: VectorDocument {
  static let url = vectorURL("prekey.json")

  var description: String
  var verifier: PrekeyVectorVerifier
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> PrekeyVectorFile { try load(from: url) }

  func withoutKeys() -> PrekeyVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    return copy
  }

  /// The submitter's roster: the verifier block's rosters, accepted in order against its anchor.
  func currentRoster() throws -> VerifiedRoster {
    let anchor = verifier.genesisAnchor
    let rosterVerifier = RosterVerifier(
      fleetID: verifier.fleetID, audiences: [RosterVerifier.audience],
      trust: .production(
        genesisAnchor: GenesisAnchor(
          vaultNode: anchor.vaultNode, vaultNodeKey: try publicKey(base64: anchor.vaultNodeKey),
          console: anchor.console, consolePresenceKey: try publicKey(base64: anchor.consolePresenceKey))),
      consoleOnlyPermissions: Set(verifier.consoleOnlyPermissions), clock: ManualClock(verifier.now),
      replayStore: InMemoryReplayStore(),
      engineVersion: try #require(SemanticVersion(unnamedVectorEngineVersion)))
    var current: VerifiedRoster?
    for name in verifier.rosters {
      current = try rosterVerifier.verify(
        try object(name), current: current, highestEpochSeen: current?.document.epoch ?? 0)
    }
    guard let current else { throw VectorError(description: "no roster") }
    return current
  }

  func mismatches() throws -> [String] {
    let roster = try currentRoster()
    var found: [String] = []
    for vectorCase in cases {
      let prekeyVerifier = PrekeyVerifier(
        roster: roster, highestEpochSeen: roster.document.epoch, clock: ManualClock(verifier.now))
      for (index, step) in vectorCase.steps.enumerated() {
        let encoded = try object(step.object)
        var result = "accepted"
        var contentHash: String?
        do {
          _ = try prekeyVerifier.check(encoded)
          contentHash = try SignedObject(parsing: encoded).contentHash.hex
        } catch let error as PrekeyRejection {
          result = error.reason
        }
        if result != step.expect || contentHash != step.contentHash {
          found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(result)")
        }
      }
    }
    return found
  }
}

struct PrekeyVectorVerifier: Codable {
  var fleetID: UUID
  var now: Int64
  var maximumLifetime: Int64
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor
  /// Names of roster objects, accepted in order: the last is the submitter's roster.
  var rosters: [String]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case now
    case maximumLifetime = "maximum_lifetime"
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case rosters
  }
}

// MARK: - Generator

/// Builds the prekey vectors with throwaway keys; only public keys are written out.
struct PrekeyVectorGenerator {
  let fleet: RosterFixture
  let vaultPresence: SoftwareCompositeSigningKey
  let now = Fixture.now

  init() throws {
    fleet = try RosterFixture(keys: .fresh)
    vaultPresence = try SoftwareCompositeSigningKey()
  }

  func file() throws -> PrekeyVectorFile {
    let objects = VectorObjects()
    var first = try fleet.genesis()
    first.identities[0].presenceKey = RosterPublicKey(
      publicKey: vaultPresence.publicKey.rawRepresentation,
      protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware))
    let firstObject = try fleet.signedByVaultAndConsole(first, rosterVersion: 0)
    var second = first
    second.version = 2
    second.epoch = 2
    second.previousHash = try SignedObject(parsing: firstObject).contentHash
    let secondObject = try fleet.signedByVaultAndConsole(second, rosterVersion: 1)
    _ = try objects.step("roster-1", firstObject, "accepted")
    _ = try objects.step("roster-2", secondObject, "accepted")
    let cases = try cases(objects)
    return PrekeyVectorFile(
      description: [
        "Prekey vectors (docs/spec/sealed-box.md, Prekeys), checked as a submitter checks them before sealing.",
        "The submitter's roster is the last of the verifier block's rosters, accepted in order against its",
        "genesis anchor at now; the second raises the epoch to 2. Run each case at now under production trust,",
        "with that roster and its epoch as the highest epoch seen. A submitter consults no replay store for a",
        "prekey, so a prekey read again is accepted again. Each step names a base64 entry in objects. Keys are",
        "throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: PrekeyVectorVerifier(
        fleetID: Fixture.fleet, now: now, maximumLifetime: PrekeyVerifier.maximumLifetime,
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
        rosters: ["roster-1", "roster-2"]),
      objects: objects.byName, cases: cases)
  }

  private func signed(
    by id: String = "worker-1", signers: [ObjectSigner]? = nil, issuedAt: Int64? = nil,
    lifetime: Int64 = 86_400, epoch: UInt64 = 2, rosterVersion: UInt64 = 2, audience: String = "fleet",
    fleetID: UUID = Fixture.fleet, type: ObjectType = .prekey, body: Data? = nil
  ) throws -> SignedObject {
    let signers = signers ?? [.identity(.rosterKey(id), key(of: id))]
    let issued = issuedAt ?? now
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime,
      epoch: epoch,
      rosterVersion: rosterVersion, signer: signers[0].reference,
      presenceSigner: signers.dropFirst().first?.reference, audience: audience)
    let body =
      try body ?? JSONEncoder().encode(PrekeyBody(publicKey: PrekeyPrivateKey().publicKeyRepresentation))
    return try SignedObject.sign(header: header, body: body, signers: signers)
  }

  private func key(of id: String) -> SoftwareCompositeSigningKey {
    switch id {
    case "vault-1": fleet.vaultNode
    case "console-1": fleet.console
    case "laptop": fleet.operatorKey
    default: fleet.worker
    }
  }

  private func cases(_ objects: VectorObjects) throws -> [VectorCase] {
    let valid = try signed()
    let slot = valid.signatures[0]
    let mirrored = reframe(
      valid,
      signatures: [
        SignatureSlot(
          signer: slot.signer, role: slot.role,
          signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
      ])
    let publicKey = try PrekeyPrivateKey().publicKeyRepresentation
    let encodedKey = publicKey.base64EncodedString()
    var unreduced = publicKey
    unreduced[0] = 0xFF
    unreduced[1] = 0xFF

    func single(_ name: String, _ description: String, _ object: Data, _ expect: String) throws -> VectorCase
    {
      VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    func body(_ text: String) throws -> Data { try signed(body: Data(text.utf8)).encoded }

    return [
      try single("valid", "By node worker-1, under roster version 2 and epoch 2.", valid.encoded, "accepted"),
      VectorCase(
        name: "read-again",
        description: "The same prekey twice, then with its ECDSA half mirrored: never a replay.",
        steps: [
          try objects.step("valid", valid.encoded, "accepted"),
          try objects.step("valid", valid.encoded, "accepted"),
          try objects.step("mirrored", mirrored, "accepted"),
        ]),
      try single(
        "vault-node", "By vault-1, a node that holds no grant: none is needed.",
        try signed(by: "vault-1").encoded,
        "accepted"),
      try single(
        "operator-device", "By laptop, an operator device.", try signed(by: "laptop").encoded,
        "signers_not_authorized"),
      try single(
        "console", "By console-1's identity key.", try signed(by: "console-1").encoded,
        "signers_not_authorized"),
      try single(
        "presence-added", "By vault-1, with its own presence signature as well.",
        try signed(signers: [
          .identity(.rosterKey("vault-1"), fleet.vaultNode), .presence(.rosterKey("vault-1"), vaultPresence),
        ]).encoded,
        "signers_not_authorized"),
      try single(
        "development-key", "By the development key, which signs no prekey.",
        try signed(signers: [.identity(.developmentKey, fleet.developmentKey)]).encoded,
        "development_signer_not_accepted"),
      try single(
        "lifetime-172800", "Expires 172800 seconds after it was issued.",
        try signed(issuedAt: now - 100, lifetime: 172_800).encoded, "accepted"),
      try single(
        "lifetime-172801", "Expires 172801 seconds after it was issued.",
        try signed(issuedAt: now - 100, lifetime: 172_801).encoded, "lifetime_too_long"),
      try single(
        "issued-at-plus-120", "Issued 120 seconds from now.", try signed(issuedAt: now + 120).encoded,
        "accepted"),
      try single(
        "issued-at-plus-121", "Issued 121 seconds from now.", try signed(issuedAt: now + 121).encoded,
        "not_yet_valid"),
      try single(
        "expired-120-ago", "Expired 120 seconds ago.",
        try signed(issuedAt: now - 3720, lifetime: 3600).encoded,
        "accepted"),
      try single(
        "expired-121-ago", "Expired 121 seconds ago.",
        try signed(issuedAt: now - 3721, lifetime: 3600).encoded,
        "expired"),
      try single(
        "epoch-1", "Signed under epoch 1, before the roster raised it to 2.",
        try signed(epoch: 1, rosterVersion: 1).encoded, "stale_epoch"),
      try single(
        "wrong-audience", "Audience workers.", try signed(audience: "workers").encoded, "wrong_audience"),
      try single(
        "wrong-fleet", "Signed for another fleet.", try signed(fleetID: Fixture.otherFleet).encoded,
        "wrong_fleet"),
      try single(
        "wrong-type", "A heartbeat object type with a prekey body.", try signed(type: .heartbeat).encoded,
        "unexpected_object_type"),
      try single(
        "newer-roster-version", "Names roster version 3, which the submitter does not hold.",
        try signed(rosterVersion: 3).encoded, "roster_stale"),
      try single(
        "short-key", "A 1215-byte public_key.",
        try body(#"{"public_key":"\#(publicKey.dropLast().base64EncodedString())"}"#), "invalid_public_key"),
      try single(
        "unreduced-key",
        "A public_key whose first ML-KEM coefficient is 4095, at least q: no box can be sealed to it.",
        try body(#"{"public_key":"\#(unreduced.base64EncodedString())"}"#), "invalid_public_key"),
      try single(
        "unknown-field", "A body member this engine does not know.",
        try body(#"{"next":true,"public_key":"\#(encodedKey)"}"#), "unknown_field"),
      try single(
        "duplicate-member-name", "public_key twice.",
        try body(#"{"public_key":"\#(encodedKey)","public_key":"\#(encodedKey)"}"#), "duplicate_member_name"),
    ]
  }
}
