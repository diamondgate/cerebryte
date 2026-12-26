import CerebryteProtocol
import Crypto
import Foundation
import Testing

// Roster chain vectors (spec/vectors/roster-chain.json): rosters accepted for their place in the chain, each
// step at its own clock. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func rosterChainVectorsVerifyAsSpecified() throws {
  #expect(try RosterChainVectorFile.load().mismatches() == [])
}

/// What only the chain rule decides: acceptance whatever the roster's age, signers and liveness judged when
/// it was issued, and refusal by the chain once a replay record has lapsed.
@Test(.timeLimit(.minutes(1))) func rosterChainVectorsCoverEveryChainOutcome() throws {
  let expected = Set(try RosterChainVectorFile.load().cases.flatMap { $0.steps.map(\.expect) })
  let chainOutcomes: Set<String> = [
    "accepted", SignedObjectRejection.signerExpired.rawValue, SignedObjectRejection.notYetValid.rawValue,
    SignedObjectRejection.rosterStale.rawValue, SignedObjectRejection.replayed.rawValue,
    RosterRejection.notBasedOnCurrentRoster.reason, RosterRejection.versionNotIncreasing.reason,
    RosterRejection.chainBroken.reason, RosterRejection.noActiveConsole.reason,
    RosterRejection.issuedBeforePredecessor.reason,
  ]
  #expect(chainOutcomes.subtracting(expected).isEmpty, "no vector for \(chainOutcomes.subtracting(expected))")
  let cases = try RosterChainVectorFile.load().cases
  #expect(cases.contains { $0.trust == "development" })
}

// The roster vectors must not change with the chain rule: this is the file as the chain rule found it. A change
// that adds a group to it updates the digest.
@Test(.timeLimit(.minutes(1))) func rosterVectorsAreUnchangedByTheChainRule() throws {
  let digest = SHA256.hash(data: try Data(contentsOf: RosterVectorFile.url))
  #expect(Data(digest).hex == "29bb101c38878c7ff030aac7a2a6a1e365cc2aaf3222495a6a9c64e8d4a2f6be")
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeRosterChainVectors() throws {
  // Two parts, each kept while its cases are unchanged: the cases under the file's anchor, and those added
  // later with their own, so adding a case never re-signs the others.
  let existing = try? RosterChainVectorFile.load()
  let shared = try kept(existing?.part(anchored: false), else: try RosterChainVectorGenerator().file())
  let anchored = try kept(
    existing?.part(anchored: true), else: try RosterChainVectorGenerator().anchoredFile())
  try write(try shared.merged(with: anchored), to: RosterChainVectorFile.url)
}

@Test(.timeLimit(.minutes(1))) func rosterChainVectorCasesWithTheirOwnAnchorShareNoObjects() throws {
  let file = try RosterChainVectorFile.load()
  let shared = file.part(anchored: false)
  let anchored = file.part(anchored: true)
  #expect(!anchored.cases.isEmpty)
  #expect(Set(shared.objects.keys).isDisjoint(with: anchored.objects.keys))
  #expect(Set(shared.objects.keys).union(anchored.objects.keys) == Set(file.objects.keys))
}

// MARK: - File format

struct RosterChainVectorFile: VectorDocument {
  static let url = vectorURL("roster-chain.json")

  var description: String
  var verifier: RosterChainVectorVerifier
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> RosterChainVectorFile { try load(from: url) }

  func withoutKeys() -> RosterChainVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    copy.verifier.developmentKey = ""
    for index in copy.cases.indices {
      copy.cases[index].genesisAnchor?.vaultNodeKey = ""
      copy.cases[index].genesisAnchor?.consolePresenceKey = ""
    }
    return copy
  }

  /// The cases verified against an anchor of their own, or against the file's, with the objects they name.
  func part(anchored: Bool) -> RosterChainVectorFile {
    var copy = self
    copy.cases = cases.filter { ($0.genesisAnchor != nil) == anchored }
    let named = Set(copy.cases.flatMap { $0.steps.map(\.object) })
    copy.objects = objects.filter { named.contains($0.key) }
    return copy
  }

  /// This file with `other`'s cases after its own, and both sets of objects.
  func merged(with other: RosterChainVectorFile) throws -> RosterChainVectorFile {
    var copy = self
    copy.cases += other.cases
    try copy.objects.merge(other.objects) { _, _ in throw VectorError(description: "object named twice") }
    return copy
  }

  func mismatches() throws -> [String] {
    let settings = verifier
    let developmentKey = try publicKey(base64: settings.developmentKey)
    var found: [String] = []
    for vectorCase in cases {
      let caseAnchor = vectorCase.genesisAnchor ?? settings.genesisAnchor
      let anchor = GenesisAnchor(
        vaultNode: caseAnchor.vaultNode, vaultNodeKey: try publicKey(base64: caseAnchor.vaultNodeKey),
        console: caseAnchor.console, consolePresenceKey: try publicKey(base64: caseAnchor.consolePresenceKey))
      let clock = ManualClock(0)
      let rosterVerifier = RosterVerifier(
        fleetID: settings.fleetID, audiences: Set(settings.audiences),
        trust: vectorCase.trust == "development"
          ? .insecureDevelopment(developmentKey: developmentKey) : .production(genesisAnchor: anchor),
        consoleOnlyPermissions: Set(settings.consoleOnlyPermissions), clock: clock,
        replayStore: InMemoryReplayStore(),
        engineVersion: try #require(SemanticVersion(unnamedVectorEngineVersion)))
      var current: VerifiedRoster?
      for (index, step) in vectorCase.steps.enumerated() {
        guard let now = step.now else { throw VectorError(description: "\(vectorCase.name) has no now") }
        clock.set(TimeInterval(now))
        let encoded = try object(step.object)
        var result = "accepted"
        var contentHash: String?
        do {
          let roster = try rosterVerifier.verify(
            encoded, current: current, highestEpochSeen: current?.document.epoch ?? 0)
          contentHash = roster.contentHash.hex
          current = roster
        } catch {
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

struct RosterChainVectorVerifier: Codable {
  var fleetID: UUID
  var audiences: [String]
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor
  var developmentKey: String

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case audiences
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case developmentKey = "development_public_key"
  }
}

// MARK: - Generator

/// Builds the chain vectors with throwaway keys; only public keys are written out.
struct RosterChainVectorGenerator {
  let fleet: RosterFixture
  /// Every roster in these vectors is issued at or after this time, and expires an hour after it is issued.
  let start = Fixture.now

  init() throws { fleet = try RosterFixture(keys: .fresh) }

  /// The cases added after the file's anchor was fixed, each verified against this generator's own anchor.
  func anchoredFile() throws -> RosterChainVectorFile {
    var file = try file()
    let objects = VectorObjects()
    file.cases = try anchoredCases(objects).map { vectorCase in
      var vectorCase = vectorCase
      vectorCase.genesisAnchor = file.verifier.genesisAnchor
      return vectorCase
    }
    file.objects = objects.byName
    return file
  }

  private func anchoredCases(_ objects: VectorObjects) throws -> [VectorCase] {
    let now = start + 700
    let secondVaultNode = try SoftwareCompositeSigningKey()
    let byVaultNode2: [ObjectSigner] = [
      .identity(.rosterKey("vault-2"), secondVaultNode),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ]
    let genesis = try signed(document(version: 1, after: nil), after: nil, issuedAt: start)
    let second = try signed(
      document(version: 2, after: genesis) { document in
        document.identities.append(
          try RosterChainVectorGenerator.vaultNode(
            "vault-2", key: secondVaultNode, like: document.identities[0]))
        document.vaultNodes.append("vault-2")
        document.identities[0].expires = start + 300
      }, after: genesis, issuedAt: start + 600)
    let backdated = try signed(document(version: 3, after: second), after: second, issuedAt: start + 200)
    let earliest = start + 600 - SignedObjectVerifier.clockTolerance
    let justBefore = try fleet.sign(
      document(version: 3, after: second), rosterVersion: 2, signers: byVaultNode2, issuedAt: earliest - 1)
    let atEarliest = try fleet.sign(
      document(version: 3, after: second), rosterVersion: 2, signers: byVaultNode2, issuedAt: earliest)
    return [
      VectorCase(
        name: "issued-before-predecessor",
        description: [
          "Version 2, issued 600 seconds after the start, adds a second vault node and makes the first expire",
          "300 seconds after the start. A version 3 the first vault node dated 200 seconds after the start,",
          "while it was still valid, is refused; so is one by the second vault node dated 121 seconds before",
          "version 2, and one dated 120 seconds before it is accepted.",
        ].joined(separator: " "),
        steps: [
          try objects.step("backdating-genesis", genesis, "accepted", now: now),
          try objects.step("backdating-second", second, "accepted", now: now),
          try objects.step(
            "backdated", backdated, RosterRejection.issuedBeforePredecessor.reason, now: now),
          try objects.step(
            "issued-before-tolerance", justBefore, RosterRejection.issuedBeforePredecessor.reason, now: now),
          try objects.step("issued-within-tolerance", atEarliest, "accepted", now: now),
        ])
    ]
  }

  /// A vault node identity like `template`, under `id` with `key`.
  static func vaultNode(
    _ id: String, key: SoftwareCompositeSigningKey, like template: RosterIdentity
  ) throws -> RosterIdentity {
    var identity = template
    identity.id = id
    identity.identityKey = RosterPublicKey(
      publicKey: key.publicKey.rawRepresentation, protection: template.identityKey.protection)
    return identity
  }

  func file() throws -> RosterChainVectorFile {
    let objects = VectorObjects()
    let cases = try cases(objects)
    return RosterChainVectorFile(
      description: [
        "Roster chain vectors (docs/spec/signed-object.md, Rosters): a roster is accepted for its place in the",
        "chain, not its age. Run each case with a fresh replay store, no current roster and a highest epoch",
        "seen of 0, setting the verifier's clock to each step's now; every accepted step becomes the current",
        "roster and raises the highest epoch seen to its epoch. Cases are under production trust with the",
        "genesis anchor below, except those with trust \"development\", which use the development key.",
        "Each step names a base64 entry in objects. Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: RosterChainVectorVerifier(
        fleetID: Fixture.fleet, audiences: [RosterVerifier.audience],
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
        developmentKey: fleet.developmentKey.publicKey.rawRepresentation.base64EncodedString()),
      objects: objects.byName, cases: cases)
  }

  /// `document` as the successor of `previous` (or the first roster), signed by the vault node and console.
  private func signed(
    _ document: RosterDocument, after previous: Data?, issuedAt: Int64, headerVersion: UInt64? = nil
  ) throws -> Data {
    try fleet.signedByVaultAndConsole(
      document, rosterVersion: headerVersion ?? previous.map { _ in document.version - 1 } ?? 0,
      issuedAt: issuedAt)
  }

  /// The genesis document as version `version`, chained to `previous`, with `change` applied.
  private func document(
    version: UInt64, after previous: Data?, _ change: (inout RosterDocument) throws -> Void = { _ in }
  ) throws -> RosterDocument {
    var document = try fleet.genesis()
    document.version = version
    document.previousHash = try previous.map { try SignedObject(parsing: $0).contentHash }
    try change(&document)
    return document
  }

  private func cases(_ objects: VectorObjects) throws -> [VectorCase] {
    let genesis = try signed(document(version: 1, after: nil), after: nil, issuedAt: start)
    let second = try signed(document(version: 2, after: genesis), after: genesis, issuedAt: start + 60)
    let third = try signed(document(version: 3, after: second), after: second, issuedAt: start + 120)
    let longAfter = start + RosterFixture.lifetime + 3 * 86_400
    let afterRetention = start + RosterFixture.lifetime + SignedObjectVerifier.clockTolerance + 1

    let vaultExpiring = try signed(
      document(version: 2, after: genesis) { $0.identities[0].expires = start + 600 }, after: genesis,
      issuedAt: start + 60)
    let signedInTime = try signed(
      document(version: 3, after: vaultExpiring) { $0.identities[0].expires = start + 600 },
      after: vaultExpiring, issuedAt: start + 300)
    let signedLate = try signed(
      document(version: 3, after: vaultExpiring), after: vaultExpiring, issuedAt: start + 700)
    let consoleExpiring = try signed(
      document(version: 2, after: genesis) { $0.identities[1].expires = start + 600 }, after: genesis,
      issuedAt: start + 60)
    let consoleExpiredWhenIssued = try signed(
      document(version: 2, after: genesis) { $0.identities[1].expires = start + 600 }, after: genesis,
      issuedAt: start + 700)

    let fork = try signed(
      document(version: 2, after: genesis) { $0.minimumEngineVersion = "0.1.1" }, after: genesis,
      issuedAt: start, headerVersion: 2)
    let onFork = try signed(document(version: 3, after: fork), after: fork, issuedAt: start)
    let futureDated = try signed(
      document(version: 1, after: nil), after: nil, issuedAt: start + SignedObjectVerifier.clockTolerance + 1)

    let parsedGenesis = try SignedObject(parsing: genesis)
    let identitySlot = parsedGenesis.signatures[0]
    let mirroredGenesis = reframe(
      parsedGenesis,
      signatures: [
        SignatureSlot(
          signer: identitySlot.signer, role: identitySlot.role,
          signature: mldsaHalf(of: identitySlot.signature)
            + (try mirrorS(of: ecdsaHalf(of: identitySlot.signature)))),
        parsedGenesis.signatures[1],
      ])
    let resigned = try fleet.vaultNode.signature(
      for: signatureInput(of: parsedGenesis), context: context(for: ObjectType.roster.name))
    let recombinedGenesis = reframe(
      parsedGenesis,
      signatures: [
        SignatureSlot(
          signer: identitySlot.signer, role: identitySlot.role,
          signature: mldsaHalf(of: identitySlot.signature) + ecdsaHalf(of: resigned)),
        parsedGenesis.signatures[1],
      ])

    let development = [ObjectSigner.identity(.developmentKey, fleet.developmentKey)]
    let developmentGenesis = try fleet.sign(
      document(version: 1, after: nil), rosterVersion: 0, signers: development, issuedAt: start)
    let developmentSecond = try fleet.sign(
      document(version: 2, after: developmentGenesis), rosterVersion: 1, signers: development,
      issuedAt: start + 60)

    func steps(_ list: [(String, Data, String, Int64)]) throws -> [VectorStep] {
      try list.map { try objects.step($0.0, $0.1, $0.2, now: $0.3) }
    }
    return [
      VectorCase(
        name: "catch-up-after-expiry",
        description: "Versions 1 to 3, received three days after the last of them expired: all accepted.",
        steps: try steps([
          ("genesis", genesis, "accepted", longAfter), ("second", second, "accepted", longAfter),
          ("third", third, "accepted", longAfter),
        ])),
      VectorCase(
        name: "signer-expired-after-signing",
        description: [
          "Version 2 makes the vault node expire 600 seconds after the start. A version 3 it signed after that",
          "is refused; the version 3 it signed before is accepted, though the vault node has expired by now.",
        ].joined(separator: " "),
        steps: try steps([
          ("genesis", genesis, "accepted", start + 1000),
          ("vault-expiring", vaultExpiring, "accepted", start + 1000),
          ("signed-late", signedLate, "signer_expired", start + 1000),
          ("signed-in-time", signedInTime, "accepted", start + 1000),
        ])),
      VectorCase(
        name: "liveness-at-issue",
        description:
          "Version 2 makes the only console expire 600 seconds after the start; it was issued before that.",
        steps: try steps([
          ("genesis", genesis, "accepted", start + 1000),
          ("console-expiring", consoleExpiring, "accepted", start + 1000),
        ])),
      VectorCase(
        name: "liveness-at-issue-refused",
        description: "The same version 2, issued after its only console expired.",
        steps: try steps([
          ("genesis", genesis, "accepted", start + 700),
          ("console-expired-when-issued", consoleExpiredWhenIssued, "no_active_console", start + 700),
        ])),
      VectorCase(
        name: "future-dated", description: "A first roster issued 121 seconds after the verifier's clock.",
        steps: try steps([("future-dated", futureDated, "not_yet_valid", start)])),
      VectorCase(
        name: "gap", description: "Version 3 straight after version 1: it names a roster the node lacks.",
        steps: try steps([
          ("genesis", genesis, "accepted", start + 120), ("third", third, "roster_stale", start + 120),
        ])
      ),
      VectorCase(
        name: "fork",
        description: [
          "After version 2, another version 2 based on version 1 whose header names version 2, then a version 3",
          "chained to that other version 2.",
        ].joined(separator: " "),
        steps: try steps([
          ("genesis", genesis, "accepted", start + 60), ("second", second, "accepted", start + 60),
          ("fork", fork, "version_not_increasing", start + 60),
          ("on-fork", onFork, "chain_broken", start + 60),
        ])),
      VectorCase(
        name: "replayed-while-held",
        description: "Version 1 again after version 2, while its record is held.",
        steps: try steps([
          ("genesis", genesis, "accepted", start + 60), ("second", second, "accepted", start + 60),
          ("genesis", genesis, "replayed", start + 100),
        ])),
      VectorCase(
        name: "refused-by-chain-after-retention",
        description: "Version 1 again after version 2, once its replay record has lapsed.",
        steps: try steps([
          ("genesis", genesis, "accepted", start + 60), ("second", second, "accepted", start + 60),
          ("genesis", genesis, "not_based_on_current_roster", afterRetention),
        ])),
      VectorCase(
        name: "mirrored-and-recombined",
        description: [
          "The first roster with its vault node's ECDSA half mirrored, then with that half from a second",
          "signature: each verifies, and each is the same signer and unique id, so a replay.",
        ].joined(separator: " "),
        steps: try steps([
          ("genesis", genesis, "accepted", start), ("mirrored-genesis", mirroredGenesis, "replayed", start),
          ("recombined-genesis", recombinedGenesis, "replayed", start),
        ])),
      try {
        var vectorCase = VectorCase(
          name: "development-catch-up",
          description:
            "Development rosters signed by the development key, received three days after they expired.",
          steps: try steps([
            ("development-genesis", developmentGenesis, "accepted", longAfter),
            ("development-second", developmentSecond, "accepted", longAfter),
          ]))
        vectorCase.trust = "development"
        return vectorCase
      }(),
    ]
  }
}
