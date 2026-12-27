import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// Clock reset vectors (spec/vectors/clock-reset.json, docs/spec/time.md, "Reset"): resets a production node
// verifies against its roster and then applies or refuses against its mark and raw clock. Signing is randomized,
// so the vectors are checked by verifying and applying, never by producing them again. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write
// A file whose cases are unchanged and still pass is left as it is.

@Test(.timeLimit(.minutes(1))) func clockResetVectorsApplyAsSpecified() throws {
  #expect(try ClockResetVectorFile.load().mismatches() == [])
}

/// Every refusal a vector can reach on one reset has one: a quarantine pending, or a reset already applied, needs
/// a node that applied one before, and a clock set back needs a node that read its clocks since it fell behind.
@Test(.timeLimit(.minutes(1))) func clockResetVectorsCoverEveryReachableRefusal() throws {
  let file = try ClockResetVectorFile.load()
  let expected = Set(file.cases.map(\.expect))
  let verifierReasons: [ClockResetRejection] = [
    .signersNotAuthorized, .invalidBody, .body(.unknownField), .object(.lifetimeTooLong),
    .object(.wrongAudience), .object(.unexpectedObjectType), .object(.developmentSignerNotAccepted),
    .object(.rosterStale),
  ]
  let nodeRefusals: [ClockResetRefusal] = [.otherNode, .markMismatch, .clockDisagrees, .expired, .notBehind]
  for reason in verifierReasons.map(\.reason) + nodeRefusals.map(\.rawValue) {
    #expect(expected.contains(reason), "no vector for \(reason)")
  }
  let limit = file.verifier.agreementLimitSeconds
  let accepted = file.cases.filter { $0.expect == "accepted" }
  #expect(accepted.contains { $0.issuedAheadOfSystem == limit })
  #expect(file.cases.contains { $0.issuedAheadOfSystem == limit + 1 && $0.expect == "clock_disagrees" })
  #expect(accepted.contains { $0.issuedAheadOfSystem == -file.verifier.maximumLifetime })
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeClockResetVectors() throws {
  try ClockResetVectorGenerator().file().write()
}

// MARK: - File format

struct ClockResetVectorFile: Codable {
  static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/clock-reset.json")

  var description: String
  var verifier: ClockResetVectorVerifier
  var objects: [String: String]
  var cases: [ClockResetVectorCase]

  static func load() throws -> ClockResetVectorFile {
    try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
  }

  /// Settings and cases only, without keys, objects or hashes: what changes when the cases do.
  var manifest: ClockResetVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    copy.objects = [:]
    for index in copy.cases.indices { copy.cases[index].contentHash = nil }
    return copy
  }

  /// Writes `self` unless the file already has the same manifest and still passes.
  func write() throws {
    if let existing = try? Self.load(),
      try vectorEncoder.encode(existing.manifest) == vectorEncoder.encode(manifest),
      try existing.mismatches().isEmpty
    {
      return
    }
    var encoded = try vectorEncoder.encode(self)
    encoded.append(Data("\n".utf8))
    try encoded.write(to: Self.url)
  }

  func object(_ name: String) throws -> Data {
    guard let object = objects[name].flatMap({ Data(base64Encoded: $0) }) else {
      throw VectorError(description: "no object named \(name)")
    }
    return object
  }

  func mismatches() throws -> [String] {
    let anchor = verifier.genesisAnchor
    let trust = RosterTrust.production(
      genesisAnchor: GenesisAnchor(
        vaultNode: anchor.vaultNode, vaultNodeKey: try publicKey(anchor.vaultNodeKey),
        console: anchor.console, consolePresenceKey: try publicKey(anchor.consolePresenceKey)))
    let roster = try RosterVerifier(
      fleetID: verifier.fleetID, audiences: Set(verifier.audiences), trust: trust,
      consoleOnlyPermissions: Set(verifier.consoleOnlyPermissions),
      clock: ManualClock(verifier.rosterVerifiedAt), replayStore: InMemoryReplayStore(),
      // A fixed engine version, so that the vectors do not depend on the version of the engine checking them.
      engineVersion: try #require(SemanticVersion("0.1.1"))
    ).verify(try object(verifier.roster), current: nil, highestEpochSeen: 0)
    var found: [String] = []
    for vectorCase in cases {
      let result = try apply(vectorCase, roster: roster, trust: trust)
      if result.outcome != vectorCase.expect || result.contentHash != vectorCase.contentHash
        || result.highWaterAfter != vectorCase.highWaterAfter
      {
        found.append("\(vectorCase.name): expected \(vectorCase.expect), got \(result.outcome)")
      }
    }
    return found
  }

  /// A node with the case's mark and raw clock, as it is after its clock was corrected: it reached the mark and its
  /// system clock was then set to the case's.
  private func apply(
    _ vectorCase: ClockResetVectorCase, roster: VerifiedRoster, trust: RosterTrust
  ) throws -> (outcome: String, contentHash: String?, highWaterAfter: Int64?) {
    let directory = try TemporaryDirectory()
    let system = ManualClock(vectorCase.node.highWater - 100)
    let node = try GuardedNode(in: directory, system: system)
    node.pass(100)
    node.step(vectorCase.node.system - vectorCase.node.highWater)
    guard node.clockGuard.status.highWater == vectorCase.node.highWater else {
      return ("node setup failed", nil, nil)
    }
    let encoded = try object(vectorCase.object)
    let reset: VerifiedClockReset
    do {
      reset = try ClockResetVerifier(fleetID: verifier.fleetID, trust: trust, clock: system).verify(
        encoded, current: roster, highestEpochSeen: roster.document.epoch)
    } catch {
      return (error.reason, nil, nil)
    }
    do {
      try node.clockGuard.applyReset(
        ClockReset(reset), nodeID: verifier.nodeID, agreementLimit: .seconds(verifier.agreementLimitSeconds))
    } catch {
      return (error.rawValue, nil, nil)
    }
    return ("accepted", reset.object.contentHash.hex, node.clockGuard.status.highWater)
  }

  private func publicKey(_ base64: String) throws -> CompositePublicKey {
    guard let data = Data(base64Encoded: base64) else {
      throw VectorError(description: "a key is not base64")
    }
    return try CompositePublicKey(rawRepresentation: data)
  }
}

struct ClockResetVectorVerifier: Codable {
  var fleetID: UUID
  var audiences: [String]
  var consoleOnlyPermissions: [String]
  var genesisAnchor: ClockResetVectorAnchor
  /// The genesis roster's object name, and the clock it is verified at.
  var roster: String
  var rosterVerifiedAt: Int64
  /// The node applying the resets.
  var nodeID: String
  var maximumLifetime: Int64
  /// The node's backwards limit, which bounds how far ahead of its raw clock a reset may be issued.
  var agreementLimitSeconds: Int64

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case audiences
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case roster
    case rosterVerifiedAt = "roster_verified_at"
    case nodeID = "node_id"
    case maximumLifetime = "maximum_lifetime"
    case agreementLimitSeconds = "agreement_limit_seconds"
  }
}

struct ClockResetVectorAnchor: Codable {
  var vaultNode: String
  var vaultNodeKey: String
  var console: String
  var consolePresenceKey: String

  enum CodingKeys: String, CodingKey {
    case vaultNode = "vault_node"
    case vaultNodeKey = "vault_node_public_key"
    case console
    case consolePresenceKey = "console_presence_public_key"
  }
}

/// A node holding mark `high_water` whose raw clock reads `system`, given one reset.
struct ClockResetVectorNode: Codable, Equatable {
  var highWater: Int64
  var system: Int64

  enum CodingKeys: String, CodingKey {
    case highWater = "high_water"
    case system
  }
}

struct ClockResetVectorCase: Codable {
  var name: String
  var description: String
  var node: ClockResetVectorNode
  var object: String
  /// "accepted", a verifier rejection, or a node's refusal.
  var expect: String
  /// Hex SHA-256 over protected header and body digest, for accepted cases.
  var contentHash: String?
  /// The node's mark once an accepted reset is applied: its raw clock.
  var highWaterAfter: Int64?
  /// How far the reset's issued_at is ahead of the node's raw clock, negative when behind it.
  var issuedAheadOfSystem: Int64

  enum CodingKeys: String, CodingKey {
    case name, description, node, object, expect
    case contentHash = "content_hash"
    case highWaterAfter = "high_water_after"
    case issuedAheadOfSystem = "issued_ahead_of_system"
  }
}

private struct VectorError: Error, CustomStringConvertible {
  let description: String
}

private let vectorEncoder: JSONEncoder = {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  return encoder
}()

extension Data {
  fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - Generator

/// Builds the vectors with throwaway keys; only public keys are written out.
struct ClockResetVectorGenerator {
  let fleet: Fleet
  let limit: Int64 = 5
  /// The node's mark, and its raw clock an hour behind it.
  let mark = Fleet.start + 100
  var raw: Int64 { mark - 3600 }

  init() throws {
    fleet = try Fleet(trust: .production, keys: .fresh)
  }

  func file() throws -> ClockResetVectorFile {
    var objects: [String: String] = [:]
    var cases: [ClockResetVectorCase] = []
    func add(
      _ name: String, _ description: String, _ object: SignedObject, expect: String,
      node: ClockResetVectorNode? = nil
    ) {
      let node = node ?? ClockResetVectorNode(highWater: mark, system: raw)
      objects[name] = object.encoded.base64EncodedString()
      let accepted = expect == "accepted"
      cases.append(
        ClockResetVectorCase(
          name: name, description: description, node: node, object: name, expect: expect,
          contentHash: accepted ? object.contentHash.hex : nil, highWaterAfter: accepted ? node.system : nil,
          issuedAheadOfSystem: object.header.issuedAt - node.system))
    }
    let vault: [ObjectSigner] = [
      .identity(.rosterKey(Fleet.vault), fleet.key(Fleet.vault)),
      .presence(.rosterKey(Fleet.console), fleet.consolePresenceKey),
    ]
    add(
      "valid", "Signed by the vault node with the console's presence, issued at the node's raw clock.",
      try signed(), expect: "accepted")
    add(
      "issued-5-ahead", "Issued 5 seconds ahead of the node's raw clock: the limit.",
      try signed(issuedAt: raw + limit), expect: "accepted")
    add(
      "issued-6-ahead", "Issued 6 seconds ahead of the node's raw clock.",
      try signed(issuedAt: raw + limit + 1), expect: "clock_disagrees")
    add(
      "issued-300-ago", "Issued 300 seconds before the node's raw clock: it expires as the node reads it.",
      try signed(issuedAt: raw - 300), expect: "accepted")
    add(
      "expired", "Issued 301 seconds before the node's raw clock, with a 300-second lifetime.",
      try signed(issuedAt: raw - 301), expect: "expired")
    add("other-node", "Names mac-2.", try signed(node: Fleet.otherMac), expect: "other_node")
    add(
      "mark-below", "Names a mark one second below the node's.", try signed(replaces: mark - 1),
      expect: "mark_mismatch")
    add(
      "mark-above", "Names a mark one second above the node's.", try signed(replaces: mark + 1),
      expect: "mark_mismatch")
    add(
      "not-behind", "The node's raw clock is within the backwards limit of its mark: it is holding.",
      try signed(issuedAt: mark - limit), expect: "not_behind",
      node: ClockResetVectorNode(highWater: mark, system: mark - limit))
    add(
      "vault-alone", "Signed by the vault node without a console's presence.",
      try signed(signers: Array(vault.prefix(1))), expect: "signers_not_authorized")
    add(
      "node-signer", "Signed by mac-1, with the console's presence.",
      try signed(signers: [.identity(.rosterKey(Fleet.mac), fleet.key(Fleet.mac)), vault[1]]),
      expect: "signers_not_authorized")
    add(
      "development-key", "Signed by the development key, which a production node never resolves.",
      try signed(signers: [.identity(.developmentKey, fleet.developmentKey)]),
      expect: "development_signer_not_accepted")
    add(
      "lifetime-301", "Expires 301 seconds after it was issued.", try signed(lifetime: 301),
      expect: "lifetime_too_long")
    add(
      "wrong-audience", "Audience coordinator.", try signed(audience: "coordinator"), expect: "wrong_audience"
    )
    add(
      "wrong-type", "A roster checkpoint object type with a reset body.", try signed(type: .rosterCheckpoint),
      expect: "unexpected_object_type")
    add(
      "newer-roster-version", "Names roster version 2, which the node does not hold.",
      try signed(rosterVersion: 2), expect: "roster_stale")
    add(
      "unknown-field", "A body member this engine does not know.",
      try signed(body: #"{"node_id":"mac-1","note":"x","reason":"x","replaces_high_water":\#(mark)}"#),
      expect: "unknown_field")
    add(
      "reason-not-printable", "A reason with a line break.",
      try signed(body: #"{"node_id":"mac-1","reason":"a\nb","replaces_high_water":\#(mark)}"#),
      expect: "invalid_body")
    let anchor = fleet.fleetTrust.rosters
    guard case .production(let genesis?) = anchor else { throw VectorError(description: "no anchor") }
    let rosterName = "roster-1"
    objects[rosterName] = fleet.roster.encoded.base64EncodedString()
    return ClockResetVectorFile(
      description: [
        "Clock reset vectors (docs/spec/time.md, Reset). The node's roster is the genesis roster, accepted",
        "against the genesis anchor at roster_verified_at. For each case the node holds mark high_water and its",
        "raw system clock reads system: it is behind when the mark is more than agreement_limit_seconds ahead",
        "of that clock. It verifies the case's object against the roster, judging no time of it, then applies",
        "it as node_id: refusing it for another node, for another mark, when it was issued more than",
        "agreement_limit_seconds ahead of the raw clock, when the raw clock is past its expires_at, or when the",
        "node is not behind, in that order. expect is accepted, the verifier's rejection or the node's refusal;",
        "an accepted reset sets the mark to the raw clock, high_water_after. Keys are throwaway; only public",
        "keys are included.",
      ].joined(separator: " "),
      verifier: ClockResetVectorVerifier(
        fleetID: Fleet.fleetID, audiences: [RosterVerifier.audience],
        consoleOnlyPermissions: ["roster.change"],
        genesisAnchor: ClockResetVectorAnchor(
          vaultNode: genesis.vaultNode,
          vaultNodeKey: genesis.vaultNodeKey.rawRepresentation.base64EncodedString(),
          console: genesis.console,
          consolePresenceKey: genesis.consolePresenceKey.rawRepresentation.base64EncodedString()),
        roster: rosterName, rosterVerifiedAt: Fleet.start, nodeID: Fleet.mac,
        maximumLifetime: ClockResetVerifier.maximumLifetime, agreementLimitSeconds: limit),
      objects: objects, cases: cases)
  }

  private func signed(
    node: String = Fleet.mac, replaces: Int64? = nil, signers: [ObjectSigner]? = nil, issuedAt: Int64? = nil,
    lifetime: Int64 = 300, rosterVersion: UInt64 = 1, audience: String = RosterVerifier.audience,
    type: ObjectType = .clockReset, body: String? = nil
  ) throws -> SignedObject {
    let signers =
      signers ?? [
        .identity(.rosterKey(Fleet.vault), fleet.key(Fleet.vault)),
        .presence(.rosterKey(Fleet.console), fleet.consolePresenceKey),
      ]
    let issued = issuedAt ?? raw
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: Fleet.fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime, epoch: 1,
      rosterVersion: rosterVersion, signer: signers[0].reference,
      presenceSigner: signers.dropFirst().first?.reference,
      audience: audience)
    let encodedBody =
      try body.map { Data($0.utf8) }
      ?? JSONEncoder().encode(
        ClockResetBody(
          nodeID: node, replacesHighWater: replaces ?? mark, reason: "clock corrected after running ahead"))
    return try SignedObject.sign(header: header, body: encodedBody, signers: signers)
  }
}
