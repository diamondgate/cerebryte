import CerebryteProtocol
import Foundation
import Testing

// Roster checkpoint vectors (spec/vectors/roster-checkpoint.json): a production node at roster version 2.
// Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func rosterCheckpointVectorsVerifyAsSpecified() throws {
  #expect(try RosterCheckpointVectorFile.load().mismatches() == [])
}

/// Every checkpoint reason a production vector can reach has one; the trust mode needs a development roster.
@Test(.timeLimit(.minutes(1))) func rosterCheckpointVectorsCoverEveryReachableRejection() throws {
  let file = try RosterCheckpointVectorFile.load()
  let expected = Set(file.cases.flatMap { $0.steps.map(\.expect) })
  let reasons: [RosterCheckpointRejection] = [
    .signersNotAuthorized, .body(.unknownField), .body(.duplicateMemberName), .body(.nonIntegerNumber),
    .invalidRosterHash, .rosterNotCurrent, .rosterMismatch, .object(.rosterStale), .object(.replayed),
    .object(.lifetimeTooLong), .object(.expired), .object(.notYetValid), .object(.wrongAudience),
    .object(.unexpectedObjectType), .object(.developmentSignerNotAccepted), .object(.presenceSignerMismatch),
  ]
  for reason in reasons { #expect(expected.contains(reason.reason), "no vector for \(reason.reason)") }
  #expect(file.cases.contains { $0.heldIssuedAt != nil })
  let ages = Set(file.staleness.compactMap { $0.checkpointIssuedAt.map { file.verifier.now - $0 } })
  #expect(ages.isSuperset(of: [899, 900, 901, 86_399, 86_400, 86_401]))
  #expect(file.staleness.contains { $0.checkpointIssuedAt == nil })
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeRosterCheckpointVectors() throws {
  try writeVectors(try RosterCheckpointVectorGenerator().file(), to: RosterCheckpointVectorFile.url)
}

// MARK: - File format

struct RosterCheckpointVectorFile: VectorDocument {
  static let url = vectorURL("roster-checkpoint.json")

  var description: String
  var verifier: RosterCheckpointVectorVerifier
  var objects: [String: String]
  var cases: [VectorCase]
  var staleness: [StalenessVector]

  static func load() throws -> RosterCheckpointVectorFile { try load(from: url) }

  func withoutKeys() -> RosterCheckpointVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    return copy
  }

  /// The node's current roster: the verifier block's rosters, accepted in order against its anchor.
  func currentRoster(clock: ManualClock) throws -> VerifiedRoster {
    let anchor = verifier.genesisAnchor
    let rosterVerifier = RosterVerifier(
      fleetID: verifier.fleetID, audiences: Set(verifier.audiences),
      trust: .production(
        genesisAnchor: GenesisAnchor(
          vaultNode: anchor.vaultNode, vaultNodeKey: try publicKey(base64: anchor.vaultNodeKey),
          console: anchor.console, consolePresenceKey: try publicKey(base64: anchor.consolePresenceKey))),
      consoleOnlyPermissions: Set(verifier.consoleOnlyPermissions), clock: clock,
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
    let clock = ManualClock(verifier.now)
    let roster = try currentRoster(clock: clock)
    var found: [String] = []
    for vectorCase in cases {
      let checkpointVerifier = RosterCheckpointVerifier(
        fleetID: verifier.fleetID, trust: .production(genesisAnchor: nil), clock: clock,
        replayStore: InMemoryReplayStore())
      var held: VerifiedCheckpoint?
      for (index, step) in vectorCase.steps.enumerated() {
        let encoded = try object(step.object)
        var result = "accepted"
        var contentHash: String?
        do {
          let checkpoint = try checkpointVerifier.verify(
            encoded, current: roster, highestEpochSeen: roster.document.epoch)
          contentHash = checkpoint.contentHash.hex
          if checkpoint.supersedes(held) { held = checkpoint }
        } catch {
          result = error.reason
        }
        if result != step.expect || contentHash != step.contentHash {
          found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(result)")
        }
      }
      if let expected = vectorCase.heldIssuedAt, held?.issuedAt != expected {
        found.append(
          "\(vectorCase.name): expected to hold \(expected), holds \(String(describing: held?.issuedAt))")
      }
    }
    for vector in staleness {
      let checkpoint = try vector.checkpointIssuedAt.map { issuedAt in
        try heldCheckpoint(issuedAt: issuedAt, naming: roster)
      }
      let measure = RosterStaleness(roster: roster, checkpoint: checkpoint)
      if measure.permits(.secretBearing, at: vector.now) != vector.secretBearing
        || measure.permits(.other, at: vector.now) != vector.other
      {
        found.append("staleness \(vector.name)")
      }
    }
    return found
  }

  /// The case named `held-at-<issued-at>` provides a checkpoint issued at `issuedAt`, verified at that time.
  private func heldCheckpoint(issuedAt: Int64, naming roster: VerifiedRoster) throws -> VerifiedCheckpoint {
    let checkpointVerifier = RosterCheckpointVerifier(
      fleetID: verifier.fleetID, trust: .production(genesisAnchor: nil), clock: ManualClock(issuedAt),
      replayStore: InMemoryReplayStore())
    return try checkpointVerifier.verify(
      try object("held-at-\(issuedAt)"), current: roster, highestEpochSeen: roster.document.epoch)
  }
}

struct RosterCheckpointVectorVerifier: Codable {
  var fleetID: UUID
  var audiences: [String]
  var now: Int64
  var maximumLifetime: Int64
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor
  /// Names of roster objects, accepted in order: the last is the node's current roster.
  var rosters: [String]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case audiences, now
    case maximumLifetime = "maximum_lifetime"
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case rosters
  }
}

/// Given a held checkpoint (an object named `held-at-<issued-at>`, or none) and the clock, what work it permits.
struct StalenessVector: Codable {
  var name: String
  var checkpointIssuedAt: Int64?
  var now: Int64
  var secretBearing: Bool
  var other: Bool

  enum CodingKeys: String, CodingKey {
    case name
    case checkpointIssuedAt = "checkpoint_issued_at"
    case now
    case secretBearing = "secret_bearing"
    case other
  }
}

// MARK: - Generator

/// Builds the checkpoint vectors with throwaway keys; only public keys are written out.
struct RosterCheckpointVectorGenerator {
  let fleet: RosterFixture
  let vaultPresence: SoftwareCompositeSigningKey
  let now = Fixture.now

  init() throws {
    fleet = try RosterFixture(keys: .fresh)
    vaultPresence = try SoftwareCompositeSigningKey()
  }

  func file() throws -> RosterCheckpointVectorFile {
    let objects = VectorObjects()
    var first = try fleet.genesis()
    first.identities[0].presenceKey = RosterPublicKey(
      publicKey: vaultPresence.publicKey.rawRepresentation,
      protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware))
    first.vaultNodes = ["vault-1", "worker-1"]
    let firstObject = try fleet.signedByVaultAndConsole(first, rosterVersion: 0)
    var second = first
    second.version = 2
    second.previousHash = try SignedObject(parsing: firstObject).contentHash
    second.vaultNodes = ["vault-1"]
    let secondObject = try fleet.signedByVaultAndConsole(second, rosterVersion: 1)
    _ = try objects.step("roster-1", firstObject, "accepted")
    _ = try objects.step("roster-2", secondObject, "accepted")
    let rosters = (
      first: try SignedObject(parsing: firstObject).contentHash,
      second: try SignedObject(parsing: secondObject).contentHash
    )
    let cases = try cases(objects, rosters: rosters)
    let staleness = try staleness(objects, rosterHash: rosters.second)
    return RosterCheckpointVectorFile(
      description: [
        "Roster checkpoint vectors (docs/spec/roster.md, Checkpoints). The node's current roster is the last of",
        "the verifier block's rosters, accepted in order against its genesis anchor at now. Run each case with a",
        "fresh replay store at now, under production trust, with that roster as the current roster and its",
        "epoch as the highest epoch seen. Each step names a base64 entry in objects. held_issued_at, where",
        "present, is the issued_at of the checkpoint a node keeps after the steps: one naming a newer roster,",
        "or the same roster issued later. Each staleness entry gives a held checkpoint (the object",
        "held-at-<checkpoint_issued_at>, verified at its own issued_at; none when absent) and a clock, and",
        "whether secret-bearing and other work are permitted. Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: RosterCheckpointVectorVerifier(
        fleetID: Fixture.fleet, audiences: [RosterVerifier.audience], now: now,
        maximumLifetime: RosterCheckpointVerifier.maximumLifetime,
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
        rosters: ["roster-1", "roster-2"]),
      objects: objects.byName, cases: cases, staleness: staleness)
  }

  private func signed(
    rosterHash: Data, signers: [ObjectSigner]? = nil, issuedAt: Int64? = nil, lifetime: Int64 = 600,
    rosterVersion: UInt64 = 2, epoch: UInt64 = 1, body: Data? = nil,
    audience: String = RosterVerifier.audience,
    type: ObjectType = .rosterCheckpoint
  ) throws -> SignedObject {
    let signers = signers ?? [.identity(.rosterKey("vault-1"), fleet.vaultNode)]
    let issued = issuedAt ?? now
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: Fixture.fleet,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime,
      epoch: epoch,
      rosterVersion: rosterVersion, signer: signers[0].reference,
      presenceSigner: signers.dropFirst().first?.reference, audience: audience)
    let body = try body ?? JSONEncoder().encode(CheckpointBody(rosterHash: rosterHash))
    return try SignedObject.sign(header: header, body: body, signers: signers)
  }

  private func cases(_ objects: VectorObjects, rosters: (first: Data, second: Data)) throws -> [VectorCase] {
    let hash = rosters.second
    let valid = try signed(rosterHash: hash)
    let older = try signed(rosterHash: hash, issuedAt: now - 60)
    let slot = valid.signatures[0]
    let mirrored = reframe(
      valid,
      signatures: [
        SignatureSlot(
          signer: slot.signer, role: slot.role,
          signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
      ])
    let second = try fleet.vaultNode.signature(
      for: signatureInput(of: valid), context: context(for: ObjectType.rosterCheckpoint.name))
    let recombined = reframe(
      valid,
      signatures: [
        SignatureSlot(
          signer: slot.signer, role: slot.role,
          signature: mldsaHalf(of: slot.signature) + ecdsaHalf(of: second))
      ])
    let encodedHash = hash.base64EncodedString()

    func single(_ name: String, _ description: String, _ object: Data, _ expect: String) throws -> VectorCase
    {
      VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    func body(_ text: String) throws -> Data { try signed(rosterHash: hash, body: Data(text.utf8)).encoded }

    var repeatCase = VectorCase(
      name: "repeat", description: "The same checkpoint twice: the second is a replay.",
      steps: [
        try objects.step("valid", valid.encoded, "accepted"),
        try objects.step("valid", valid.encoded, "replayed"),
      ])
    repeatCase.heldIssuedAt = now
    var olderAfterNewer = VectorCase(
      name: "older-after-newer",
      description:
        "A checkpoint issued 60 seconds earlier, after the newer one: accepted, and the newer is kept.",
      steps: [
        try objects.step("valid", valid.encoded, "accepted"),
        try objects.step("older", older.encoded, "accepted"),
      ])
    olderAfterNewer.heldIssuedAt = now
    return [
      try single(
        "valid", "By the vault node, naming roster version 2, issued now.", valid.encoded, "accepted"),
      repeatCase, olderAfterNewer,
      try single(
        "former-vault-node", "By worker-1, a vault node in version 1 that version 2 no longer names.",
        try signed(rosterHash: hash, signers: [.identity(.rosterKey("worker-1"), fleet.worker)]).encoded,
        "signers_not_authorized"),
      try single(
        "console-signer", "By the console's identity key.",
        try signed(rosterHash: hash, signers: [.identity(.rosterKey("console-1"), fleet.console)]).encoded,
        "signers_not_authorized"),
      try single(
        "presence-added", "By the vault node, with its own presence signature as well.",
        try signed(
          rosterHash: hash,
          signers: [
            .identity(.rosterKey("vault-1"), fleet.vaultNode),
            .presence(.rosterKey("vault-1"), vaultPresence),
          ]
        ).encoded,
        "signers_not_authorized"),
      try single(
        "console-presence-added", "By the vault node, with the console's presence signature.",
        try signed(
          rosterHash: hash,
          signers: [
            .identity(.rosterKey("vault-1"), fleet.vaultNode),
            .presence(.rosterKey("console-1"), fleet.consolePresence),
          ]
        ).encoded,
        "presence_signer_mismatch"),
      try single(
        "development-key", "By the development key, which a production node never resolves.",
        try signed(rosterHash: hash, signers: [.identity(.developmentKey, fleet.developmentKey)]).encoded,
        "development_signer_not_accepted"),
      try single(
        "wrong-audience", "Audience worker-1.", try signed(rosterHash: hash, audience: "worker-1").encoded,
        "wrong_audience"),
      try single(
        "wrong-type", "A roster object type with a checkpoint body.",
        try signed(rosterHash: hash, type: .roster).encoded, "unexpected_object_type"),
      try single(
        "lifetime-901", "Expires 901 seconds after it was issued.",
        try signed(rosterHash: hash, lifetime: 901).encoded, "lifetime_too_long"),
      try single(
        "expired", "Issued 1100 seconds ago with a 900-second lifetime.",
        try signed(rosterHash: hash, issuedAt: now - 1100, lifetime: 900).encoded, "expired"),
      try single(
        "not-yet-valid", "Issued 121 seconds from now.",
        try signed(rosterHash: hash, issuedAt: now + 121).encoded, "not_yet_valid"),
      try single(
        "older-roster-version", "Names roster version 1.",
        try signed(rosterHash: rosters.first, rosterVersion: 1).encoded, "roster_not_current"),
      try single(
        "newer-roster-version", "Names roster version 3, which the node does not hold.",
        try signed(rosterHash: hash, rosterVersion: 3).encoded, "roster_stale"),
      try single(
        "other-hash", "Names roster version 2 with another content hash: a fork.",
        try signed(rosterHash: Data(repeating: 7, count: 32)).encoded, "roster_mismatch"),
      try single(
        "epoch-mismatch", "Names roster version 2 under epoch 2; the roster's epoch is 1.",
        try signed(rosterHash: hash, epoch: 2).encoded, "roster_mismatch"),
      try single(
        "unknown-field", "A body member this engine does not know.",
        try body(#"{"next":true,"roster_hash":"\#(encodedHash)"}"#), "unknown_field"),
      try single(
        "duplicate-member-name", "roster_hash twice.",
        try body(#"{"roster_hash":"\#(encodedHash)","roster_hash":"\#(encodedHash)"}"#),
        "duplicate_member_name"),
      try single(
        "non-integer-number", "A number written as 1.0.", try body(#"{"roster_hash":1.0}"#),
        "non_integer_number"),
      try single(
        "short-hash", "A 31-byte roster_hash.",
        try body(#"{"roster_hash":"\#(Data(repeating: 1, count: 31).base64EncodedString())"}"#),
        "invalid_roster_hash"),
      VectorCase(
        name: "mirrored-and-recombined",
        description:
          "The valid checkpoint with its ECDSA half mirrored, then from a second signature: replays.",
        steps: [
          try objects.step("valid", valid.encoded, "accepted"),
          try objects.step("mirrored", mirrored, "replayed"),
          try objects.step("recombined", recombined, "replayed"),
        ]),
    ]
  }

  private func staleness(_ objects: VectorObjects, rosterHash: Data) throws -> [StalenessVector] {
    var vectors = [
      StalenessVector(
        name: "no-checkpoint", checkpointIssuedAt: nil, now: now, secretBearing: false, other: false)
    ]
    let ages: [(Int64, Bool, Bool)] = [
      (-60, true, true), (899, true, true), (900, true, true), (901, false, true), (86_399, false, true),
      (86_400, false, true), (86_401, false, false),
    ]
    for (age, secretBearing, other) in ages {
      let issuedAt = now - age
      _ = try objects.step(
        "held-at-\(issuedAt)", try signed(rosterHash: rosterHash, issuedAt: issuedAt).encoded, "accepted")
      vectors.append(
        StalenessVector(
          name: age < 0 ? "vault-clock-ahead" : "age-\(age)", checkpointIssuedAt: issuedAt, now: now,
          secretBearing: secretBearing, other: other))
    }
    return vectors
  }
}
