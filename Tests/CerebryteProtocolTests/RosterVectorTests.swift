import CerebryteProtocol
import Foundation
import Testing

// Roster vectors (spec/vectors/roster.json): a production verifier with an enrollment anchor. Each case starts
// with no roster; every accepted step becomes the current roster. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func rosterVectorsVerifyAsSpecified() throws {
  #expect(try RosterVectorFile.load().mismatches() == [])
}

/// Roster reasons no vector can reach, and why.
private let unreachableRosterRejections: [String: String] = [
  RosterRejection.trustModeMismatch.reason:
    "needs a current roster from the other trust mode; vectors are production only",
  RosterRejection.genesisNotAnchored.reason: "the vector verifier always has an enrollment anchor",
  RosterRejection.epochRegressed.reason:
    "the highest epoch seen rises with every accepted roster, so stale_epoch or header_mismatch comes first",
]

/// Across the roster and roster chain vectors: roster.json is fixed, so reasons added since are in the chain
/// file.
@Test(.timeLimit(.minutes(1))) func rosterVectorsCoverEveryReachableRosterRejection() throws {
  let expected = Set(
    try RosterVectorFile.load().cases.flatMap { $0.steps.map(\.expect) }
      + RosterChainVectorFile.load().cases.flatMap { $0.steps.map(\.expect) })
  #expect(everyRosterRejection.allSatisfy(isRosterLevel))
  for rejection in everyRosterRejection where unreachableRosterRejections[rejection.reason] == nil {
    #expect(expected.contains(rejection.reason), "no vector for \(rejection.reason)")
  }
}

/// Every roster-level reason (the signed-object reasons have their own coverage test). Keep in step with
/// ``isRosterLevel(_:)``, whose switch has no default so a new reason fails to compile until it is listed.
private let everyRosterRejection: [RosterRejection] = [
  .notBasedOnCurrentRoster, .signersNotAuthorized, .trustModeMismatch, .genesisNotAnchored, .anchorMismatch,
  .anchorNotActive, .malformedBody, .duplicateMemberName, .nonASCIIMemberName, .nonIntegerNumber,
  .unknownField,
  .integerOutOfRange, .headerMismatch, .epochRegressed, .invalidGenesis, .versionNotIncreasing, .chainBroken,
  .issuedBeforePredecessor, .unsupportedMinimumSuite, .invalidEngineVersion,
  .engineTooOld(minimum: "2.0.0", engine: "1.0.0"), .invalidName, .duplicateName, .unknownRole,
  .unknownTier, .invalidPattern,
  .emptyScopeList, .invalidBuiltinRole, .malformedKey, .duplicateKey, .invalidVaultNode,
  .consoleOnlyPermissionBoundRemotely, .noActiveVaultNode, .noActiveConsole, .invalidScope, .scopeNotAllowed,
  .nodeOnlyPermissionBoundToNonNode, .missingCapacityCaps, .invalidCapacityCaps, .conditionNotAllowed,
  .invalidSchedulingBounds, .invalidRelay, .invalidRelayUse, .deviceOnlyPermissionBoundToNonDevice,
  .routeAndServeShared, .vaultNodeServes, .reservedName,
]

private func isRosterLevel(_ rejection: RosterRejection) -> Bool {
  switch rejection {
  case .object: false
  case .notBasedOnCurrentRoster, .signersNotAuthorized, .trustModeMismatch, .genesisNotAnchored,
    .anchorMismatch,
    .anchorNotActive, .malformedBody, .duplicateMemberName, .nonASCIIMemberName, .nonIntegerNumber,
    .unknownField,
    .integerOutOfRange, .headerMismatch, .epochRegressed, .invalidGenesis, .versionNotIncreasing,
    .chainBroken, .issuedBeforePredecessor,
    .unsupportedMinimumSuite, .invalidEngineVersion, .engineTooOld, .invalidName, .duplicateName,
    .unknownRole, .unknownTier, .invalidPattern,
    .emptyScopeList, .invalidBuiltinRole, .malformedKey, .duplicateKey, .invalidVaultNode,
    .consoleOnlyPermissionBoundRemotely, .noActiveVaultNode, .noActiveConsole, .invalidScope,
    .scopeNotAllowed, .nodeOnlyPermissionBoundToNonNode, .missingCapacityCaps, .invalidCapacityCaps,
    .conditionNotAllowed, .invalidSchedulingBounds, .invalidRelay, .invalidRelayUse,
    .deviceOnlyPermissionBoundToNonDevice, .routeAndServeShared, .vaultNodeServes, .reservedName:
    true
  }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeRosterVectors() throws {
  let existing = try? RosterVectorFile.load()
  try write(
    try RosterVectorFile(keeping: existing, generated: try RosterVectorGenerator.groups()),
    to: RosterVectorFile.url)
}

/// Each group of cases names only its own objects and has an anchor no other group has, so each can be kept or
/// regenerated alone.
@Test(.timeLimit(.minutes(1))) func rosterVectorGroupsShareNoAnchorsOrObjects() throws {
  let file = try RosterVectorFile.load()
  let groups = file.groups()
  #expect(groups[0].cases.allSatisfy { $0.genesisAnchor == nil })
  #expect(groups.dropFirst().allSatisfy { $0.cases.allSatisfy { $0.genesisAnchor != nil } })
  var objects: Set<String> = []
  var keys: Set<String> = []
  for group in groups {
    let anchor = group.cases[0].genesisAnchor ?? file.verifier.genesisAnchor
    #expect(keys.insert(anchor.vaultNodeKey).inserted)
    #expect(keys.insert(anchor.consolePresenceKey).inserted)
    #expect(objects.isDisjoint(with: group.objects.keys))
    objects.formUnion(group.objects.keys)
  }
  #expect(objects == Set(file.objects.keys))
}

/// The writer keeps every group whose cases are unchanged byte for byte, and re-signs only a group that changed
/// or is new.
@Test(.timeLimit(.minutes(1))) func theRosterVectorWriterReSignsOnlyGroupsThatChanged() throws {
  let file = try RosterVectorFile.load()
  let generated = try RosterVectorGenerator.groups()
  #expect(file.groups().count == generated.count)
  #expect(try encodedVector(try RosterVectorFile(keeping: file, generated: generated)) == encodedVector(file))

  // A description that changed re-signs nothing.
  var redescribed = file
  redescribed.description += " Changed."
  #expect(
    try encodedVector(try RosterVectorFile(keeping: redescribed, generated: generated)) == encodedVector(file)
  )

  // A group added after the others.
  let groups = file.groups()
  var withoutLast = groups[0]
  for group in groups.dropFirst().dropLast() { withoutLast = try withoutLast.merged(with: group) }
  let appended = try RosterVectorFile(keeping: withoutLast, generated: generated)
  let appendedGroups = appended.groups()
  for (kept, original) in zip(appendedGroups.dropLast(), file.groups().dropLast()) {
    #expect(try encodedVector(kept) == encodedVector(original))
  }
  #expect(appendedGroups.count == groups.count)
  let added = try #require(appendedGroups.last)
  #expect(added.cases.map(\.name) == groups[groups.count - 1].cases.map(\.name))
  #expect(
    added.cases[0].genesisAnchor?.vaultNodeKey
      != groups[groups.count - 1].cases[0].genesisAnchor?.vaultNodeKey)
  #expect(try appended.mismatches() == [])

  // Groups are matched by their cases, not their position: with a group missing, the groups after it are kept.
  let withoutSecond = try groups[0].merged(with: groups[2])
  let refilled = try RosterVectorFile(keeping: withoutSecond, generated: generated).groups()
  #expect(try encodedVector(refilled[0]) == encodedVector(groups[0]))
  #expect(refilled[1].cases.map(\.name) == groups[1].cases.map(\.name))
  #expect(refilled[1].cases[0].genesisAnchor?.vaultNodeKey != groups[1].cases[0].genesisAnchor?.vaultNodeKey)
  #expect(try encodedVector(refilled[2]) == encodedVector(groups[2]))

  // A group whose cases changed, or whose objects no longer verify, is re-signed alone.
  var changed = file
  let first = try #require(changed.cases.firstIndex { $0.genesisAnchor != nil })
  changed.cases[first].description += " Changed."
  var broken = file
  let object = file.cases[first].steps[0].object
  broken.objects[object] = file.objects[file.cases[0].steps[0].object]
  for altered in [changed, broken] {
    let regenerated = try RosterVectorFile(keeping: altered, generated: generated).groups()
    #expect(try encodedVector(regenerated[0]) == encodedVector(groups[0]))
    // Re-signed with keys of its own, from the generator's cases.
    #expect(
      regenerated[1].cases[0].genesisAnchor?.vaultNodeKey != groups[1].cases[0].genesisAnchor?.vaultNodeKey)
    #expect(regenerated[1].cases.map(\.description) == groups[1].cases.map(\.description))
    #expect(try encodedVector(regenerated[2]) == encodedVector(groups[2]))
    #expect(try RosterVectorFile(keeping: altered, generated: generated).mismatches() == [])
  }
}

// MARK: - File format

struct RosterVectorFile: VectorDocument {
  static let url = vectorURL("roster.json")

  var description: String
  var verifier: RosterVectorVerifier
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> RosterVectorFile { try load(from: url) }

  func withoutKeys() -> RosterVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    for index in copy.cases.indices {
      copy.cases[index].genesisAnchor?.vaultNodeKey = ""
      copy.cases[index].genesisAnchor?.consolePresenceKey = ""
      if copy.cases[index].developmentKey != nil { copy.cases[index].developmentKey = "" }
    }
    return copy
  }

  /// The groups of cases, in file order: those verified against the file's anchor, then each group with an anchor
  /// of its own, each with the objects it names.
  func groups() -> [RosterVectorFile] {
    var anchors: [String?] = []
    for vectorCase in cases where !anchors.contains(vectorCase.genesisAnchor?.vaultNodeKey) {
      anchors.append(vectorCase.genesisAnchor?.vaultNodeKey)
    }
    return anchors.map { anchor in
      var copy = self
      copy.cases = cases.filter { $0.genesisAnchor?.vaultNodeKey == anchor }
      let named = Set(copy.cases.flatMap { $0.steps.map(\.object) })
      copy.objects = objects.filter { named.contains($0.key) }
      return copy
    }
  }

  /// This file with `other`'s cases after its own, and both sets of objects.
  func merged(with other: RosterVectorFile) throws -> RosterVectorFile {
    var copy = self
    copy.cases += other.cases
    try copy.objects.merge(other.objects) { _, _ in throw VectorError(description: "object named twice") }
    return copy
  }

  func mismatches() throws -> [String] {
    let settings = verifier
    var found: [String] = []
    for vectorCase in cases {
      let caseAnchor = vectorCase.genesisAnchor ?? settings.genesisAnchor
      let anchor = GenesisAnchor(
        vaultNode: caseAnchor.vaultNode, vaultNodeKey: try publicKey(base64: caseAnchor.vaultNodeKey),
        console: caseAnchor.console, consolePresenceKey: try publicKey(base64: caseAnchor.consolePresenceKey))
      let trust: RosterTrust
      if vectorCase.trust == "development" {
        guard let key = vectorCase.developmentKey else {
          throw VectorError(description: "\(vectorCase.name) has no development key")
        }
        trust = .insecureDevelopment(developmentKey: try publicKey(base64: key))
      } else {
        trust = .production(genesisAnchor: anchor)
      }
      let rosterVerifier = RosterVerifier(
        fleetID: settings.fleetID, audiences: Set(settings.audiences), trust: trust,
        consoleOnlyPermissions: Set(settings.consoleOnlyPermissions), clock: ManualClock(settings.now),
        replayStore: InMemoryReplayStore(),
        engineVersion: try #require(
          SemanticVersion(vectorCase.engineVersion ?? unnamedVectorEngineVersion)))
      var current: VerifiedRoster?
      var highestEpochSeen: UInt64 = 0
      for (index, step) in vectorCase.steps.enumerated() {
        let encoded = try object(step.object)
        var result = "accepted"
        var contentHash: String?
        var detail: VectorEngineDetail?
        do {
          let roster = try rosterVerifier.verify(
            encoded, current: current, highestEpochSeen: highestEpochSeen)
          contentHash = roster.contentHash.hex
          current = roster
          highestEpochSeen = max(highestEpochSeen, roster.document.epoch)
        } catch {
          result = error.reason
          if case .engineTooOld(let minimum, let engine) = error {
            detail = VectorEngineDetail(minimumEngineVersion: minimum, engineVersion: engine)
          }
        }
        if result != step.expect || contentHash != step.contentHash || detail != step.detail {
          found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(result)")
        }
      }
    }
    return found
  }
}

extension RosterVectorFile {
  /// The file from the generated groups, in order, keeping each existing group with the same cases and settings
  /// whose objects still verify, wherever it was in the file, so adding a group never re-signs another. The
  /// description is the generator's: it belongs to no group.
  init(keeping existing: RosterVectorFile?, generated: [RosterVectorFile]) throws {
    let existingGroups = existing?.groups() ?? []
    var file: RosterVectorFile?
    for group in generated {
      // Matched by its cases and settings, so a group missing or moved never re-signs the others.
      let manifest = try encodedVector(group.groupManifest)
      let match = try existingGroups.first { try encodedVector($0.groupManifest) == manifest }
      let keptGroup = try match.flatMap { try $0.mismatches().isEmpty ? $0 : nil } ?? group
      file = try file.map { try $0.merged(with: keptGroup) } ?? keptGroup
    }
    guard var file, let description = generated.first?.description else {
      throw VectorError(description: "no roster vector groups")
    }
    file.description = description
    self = file
  }

  private var groupManifest: RosterVectorFile {
    var copy = manifest
    copy.description = ""
    return copy
  }
}

struct RosterVectorVerifier: Codable {
  var fleetID: UUID
  var audiences: [String]
  var now: Int64
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case audiences, now
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
  }
}

struct VectorAnchor: Codable {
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

// MARK: - Generator

/// Builds the roster vectors with throwaway keys; only public keys are written out. Rosters hold only the
/// identities a case needs, starting from a vault node and a console.
struct RosterVectorGenerator {
  let fleet: RosterFixture

  init() throws { fleet = try RosterFixture(keys: .fresh) }

  /// Every group of cases, in file order, each from a generator with keys of its own. Cases added later go in a
  /// new group at the end: changing a group re-signs all of its cases.
  static func groups() throws -> [RosterVectorFile] {
    [
      try RosterVectorGenerator().file(),
      try RosterVectorGenerator().anchoredFile { try $0.anchoredCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.repositoryScopeCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.repositoryPrefixCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.relayCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.relayRecordCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.engineVersionCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.modelGatewayCases($1) },
      try RosterVectorGenerator().anchoredFile { try $0.reservedIDCases($1) },
    ]
  }

  /// Cases added after the file's anchor was fixed, each verified against this generator's own anchor.
  func anchoredFile(
    _ cases: (RosterVectorGenerator, VectorObjects) throws -> [VectorCase]
  ) throws -> RosterVectorFile {
    var file = try file()
    let objects = VectorObjects()
    file.cases = try cases(self, objects).map { vectorCase in
      var vectorCase = vectorCase
      vectorCase.genesisAnchor = file.verifier.genesisAnchor
      return vectorCase
    }
    file.objects = objects.byName
    return file
  }

  func file() throws -> RosterVectorFile {
    let objects = VectorObjects()
    let cases = try cases(objects)
    return RosterVectorFile(
      description: [
        "Roster test vectors (docs/spec/signed-object.md, Rosters; docs/spec/roster.md). Production trust with",
        "the enrollment anchor below. Run each case with a fresh replay store, no current roster and a highest",
        "epoch seen of 0; every accepted step becomes the current roster and raises the highest epoch seen to",
        "its epoch. Each step names a base64 entry in objects and expects \"accepted\" or a rejection reason.",
        "A case with an engine_version is run by an engine of that version; a case without one assumes an",
        "engine at 0.1.1 or later. A step expecting engine_too_old has a detail with the versions its refusal",
        "names. A case with trust \"development\" is verified under its own development_public_key instead,",
        "with the same fresh state.",
        "Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: verifier, objects: objects.byName, cases: cases)
  }

  /// The roster limit vectors (spec/vectors/roster-limits.json): roster.json's shape, under this generator's anchor.
  /// Their rosters are too large to keep beside roster.json's.
  func limitFile() throws -> RosterVectorFile {
    let objects = VectorObjects()
    let cases = try relayMarkLimitCases(objects)
    return RosterVectorFile(
      description: [
        "Roster limit test vectors (docs/spec/roster.md, Relay), in the shape of roster.json. Production trust",
        "with the enrollment anchor below. Run each case with a fresh replay store, no current roster and a",
        "highest epoch seen of 0; every accepted step becomes the current roster and raises the highest epoch",
        "seen to its epoch. Each step names a base64 entry in objects and expects \"accepted\" or a rejection",
        "reason. The cases assume an engine at 0.1.1 or later.",
        "Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: verifier, objects: objects.byName, cases: cases)
  }

  private var verifier: RosterVectorVerifier {
    RosterVectorVerifier(
      fleetID: Fixture.fleet, audiences: ["fleet"], now: Fixture.now,
      consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
      genesisAnchor: VectorAnchor(
        vaultNode: "vault-1",
        vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
        console: "console-1",
        consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()))
  }

  /// The smallest replaceable roster: the anchored vault node and console.
  private func genesis(_ change: (inout RosterDocument) -> Void = { _ in }) -> RosterDocument {
    let protection = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func key(_ signingKey: SoftwareCompositeSigningKey) -> RosterPublicKey {
      RosterPublicKey(publicKey: signingKey.publicKey.rawRepresentation, protection: protection)
    }
    var document = RosterDocument(
      fleetID: Fixture.fleet, version: 1, previousHash: nil, epoch: 1, minimumEngineVersion: "0.1.0",
      minimumSuite: 1, tiers: [], roles: [],
      identities: [
        RosterIdentity(
          id: "vault-1", kind: .node, owner: "operator", identityKey: key(fleet.vaultNode), presenceKey: nil,
          deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil,
          capacityCaps: CapacityCaps(memoryBytes: 68_719_476_736, cpuMillis: 16_000)),
        RosterIdentity(
          id: "console-1", kind: .console, owner: "operator", identityKey: key(fleet.console),
          presenceKey: key(fleet.consolePresence), deviceClass: "mac", labels: [], bindings: [],
          status: .active,
          expires: nil),
      ],
      vaultNodes: ["vault-1"], releaseKeys: [], recoveryKey: nil)
    change(&document)
    return document
  }

  private func next(after previous: Data, _ change: (inout RosterDocument) -> Void = { _ in }) throws
    -> RosterDocument
  {
    var document = genesis()
    document.version = 2
    document.previousHash = try SignedObject(parsing: previous).contentHash
    change(&document)
    return document
  }

  private var vaultAndConsole: [ObjectSigner] {
    [
      .identity(.rosterKey("vault-1"), fleet.vaultNode),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ]
  }

  private func signed(
    _ document: RosterDocument, rosterVersion: UInt64, signers: [ObjectSigner]? = nil
  ) throws -> Data {
    try fleet.sign(
      body: fleet.encode(document), rosterVersion: rosterVersion, epoch: document.epoch,
      signers: signers ?? vaultAndConsole)
  }

  private func signed(body: Data, rosterVersion: UInt64 = 0, epoch: UInt64 = 1, uniqueID: UUID? = nil) throws
    -> Data
  {
    try fleet.sign(
      body: body, rosterVersion: rosterVersion, epoch: epoch, signers: vaultAndConsole,
      uniqueID: uniqueID ?? SignedObjectHeader.newUniqueID())
  }

  private func role(_ name: String, _ grant: Grant, builtin: Bool = false) -> RosterRole {
    RosterRole(name: name, builtin: builtin, grants: [grant])
  }

  private func readGrant(_ scope: GrantScope) -> Grant {
    Grant(permission: "jobs.read", scope: scope, condition: .none)
  }

  /// Repository scope entries: a group of its own, added after the scheduling bounds.
  private func repositoryScopeCases(_ objects: VectorObjects) throws -> [VectorCase] {
    func single(_ name: String, _ description: String, _ repos: [String], _ expect: String) throws
      -> VectorCase
    {
      let object = try signed(
        genesis { $0.roles = [role("reader", readGrant(GrantScope(repos: repos)))] }, rosterVersion: 0)
      return VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    return try [
      single(
        "repository-scope-prefix", "Repository scope entries: a name, and the prefix of one followed by *.",
        ["github.com/example/app", "github.com/example/*"], "accepted"),
      single(
        "repository-scope-uppercase", "A repository scope entry with an uppercase letter.",
        ["github.com/Example/app"], "invalid_pattern"),
      single(
        "repository-scope-dot-dot", "A repository scope entry with a .. segment.", ["github.com/../app"],
        "invalid_pattern"),
      single(
        "repository-scope-four-segments", "A repository scope entry with four segments.",
        ["github.com/example/app/extra"], "invalid_pattern"),
    ]
  }

  /// Repository prefixes: `*` only alone or after a `/`, a group of its own.
  private func repositoryPrefixCases(_ objects: VectorObjects) throws -> [VectorCase] {
    try [
      (
        "repository-scope-owner-prefix", "A repository prefix ending at an owner: github.com/acme/*.",
        "github.com/acme/*", "accepted"
      ),
      (
        "repository-scope-mid-host", "A repository prefix ending part way through the host.", "github.com*",
        "invalid_pattern"
      ),
      (
        "repository-scope-mid-owner", "A repository prefix ending part way through the owner.",
        "github.com/acme*",
        "invalid_pattern"
      ),
      (
        "repository-scope-mid-name", "A repository prefix ending part way through the name.",
        "github.com/acme/app-*", "invalid_pattern"
      ),
    ].map { name, description, pattern, expect in
      let object = try signed(
        genesis { $0.roles = [role("reader", readGrant(GrantScope(repos: [pattern])))] }, rosterVersion: 0)
      return VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
  }

  /// The relay record and the identities' relay marks: a group of its own.
  private func relayCases(_ objects: VectorObjects) throws -> [VectorCase] {
    let relayID = "5f0c8e2a9b7d4c31a6e8f2b0d9c7a514"
    let genesisBody = try fleet.encode(genesis())
    func single(_ name: String, _ description: String, _ object: Data, _ expect: String) throws -> VectorCase
    {
      VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    func withRelay(
      _ name: String, _ description: String, _ origins: [String], _ expect: String = "invalid_relay"
    ) throws -> VectorCase {
      try single(
        name, description,
        try signed(genesis { $0.relay = RosterRelay(id: relayID, origins: origins) }, rosterVersion: 0),
        expect)
    }
    func label(_ letter: String, _ count: Int) -> String { String(repeating: letter, count: count) }
    let relayGenesis = try signed(genesis(), rosterVersion: 0)
    let genesisWithRelay = try signed(
      genesis { $0.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"]) },
      rosterVersion: 0)
    let genesisWithNode = try signed(
      genesis { $0.identities.append(identity(relayID, .node, fleet.worker)) }, rosterVersion: 0)
    // Three 63-byte labels, one of `last` bytes and `.example`: 200 + `last` bytes.
    func host(lastLabel last: Int) -> String {
      [label("a", 63), label("b", 63), label("c", 63), label("d", last), "example"].joined(separator: ".")
    }
    return try [
      withRelay(
        "relay-valid",
        "A relay record with four origins: one with port 8443 and one whose first label is an xn-- label.",
        [
          "https://relay.example.com", "https://relay.example.net:8443", "https://xn--bcher-kva.example",
          "https://r1.example.org",
        ], "accepted"),
      withRelay(
        "relay-at-limits",
        "Origins at the limits: a 63-byte label, a 253-byte host, and ports 1 and 65535.",
        [
          "https://\(label("a", 63)).example", "https://\(host(lastLabel: 53))",
          "https://relay.example.com:1",
          "https://relay.example.com:65535",
        ], "accepted"),
      single(
        "relay-unknown-member", "A relay record with a member this engine does not know.",
        try signed(
          body: Data(
            #"{"relay":{"id":"\#(relayID)","origins":["https://relay.example.com"],"port":8443},"#.utf8)
            + genesisBody.dropFirst()),
        "unknown_field"),
      single(
        "relay-id-collision", "The relay record's id is also the id of an identity in the roster.",
        try signed(
          genesis {
            $0.identities.append(identity(relayID, .node, fleet.worker))
            $0.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
          }, rosterVersion: 0),
        "invalid_relay"),
      withRelay("relay-port-zero", "An origin with port 0.", ["https://relay.example.com:0"]),
      withRelay("relay-port-too-high", "An origin with port 65536.", ["https://relay.example.com:65536"]),
      withRelay("relay-port-leading-zero", "An origin with port 08443.", ["https://relay.example.com:08443"]),
      withRelay(
        "relay-port-443", "An origin with port 443, which has a shorter spelling.",
        ["https://relay.example.com:443"]
      ),
      withRelay(
        "relay-u-label", "An origin whose host has a non-ASCII label.", ["https://b\u{FC}cher.example"]),
      withRelay("relay-single-label", "An origin whose host is a single label.", ["https://relay"]),
      withRelay(
        "relay-trailing-dot", "An origin whose host ends with a dot.", ["https://relay.example.com."]),
      withRelay(
        "relay-label-64-bytes", "An origin whose host has a 64-byte label.",
        ["https://\(label("a", 64)).example"]),
      withRelay(
        "relay-host-254-bytes", "An origin whose host is 254 bytes.", ["https://\(host(lastLabel: 54))"]),
      withRelay("relay-ipv6-literal", "An origin whose host is the IPv6 literal [::1].", ["https://[::1]"]),
      withRelay(
        "relay-ipv4-literal", "An origin whose host is the IPv4 literal 192.0.2.1.", ["https://192.0.2.1"]),
      withRelay(
        "relay-numeric-last-label", "An origin whose last label is all digits.", ["https://relay.example.123"]
      ),
      withRelay("relay-hex-last-label", "An origin whose last label is 0x7f.", ["https://relay.0x7f"]),
      withRelay(
        "relay-label-leading-hyphen", "An origin whose first label starts with -.",
        ["https://-relay.example.com"]),
      withRelay(
        "relay-uppercase-host", "An origin whose host has an uppercase letter.", ["https://Relay.example.com"]
      ),
      withRelay("relay-no-origins", "A relay record with no origins.", []),
      withRelay(
        "relay-duplicate-origins", "A relay record listing the same origin twice.",
        ["https://relay.example.com", "https://relay.example.com"]),
      single(
        "relay-id-uppercase-hex", "A relay id of 32 hex digits, some of them uppercase.",
        try signed(
          genesis {
            $0.relay = RosterRelay(id: relayID.uppercased(), origins: ["https://relay.example.com"])
          },
          rosterVersion: 0),
        "invalid_relay"),
      single(
        "relay-and-scheduling-faults",
        "An origin with port 443 and a queued_limit bound whose min is above its max: the bounds are checked first.",
        try signed(
          genesis {
            $0.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com:443"])
            $0.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4))
          }, rosterVersion: 0),
        "invalid_scheduling_bounds"),
      VectorCase(
        name: "relay-and-liveness-faults",
        description: [
          "Version 2 suspends the only console and has an origin with port 443: the relay record is checked before",
          "liveness.",
        ].joined(separator: " "),
        steps: [
          try objects.step("relay-genesis", relayGenesis, "accepted"),
          try objects.step(
            "relay-and-liveness-faults",
            try signed(
              try next(after: relayGenesis) {
                $0.identities[1].status = .suspended
                $0.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com:443"])
              }, rosterVersion: 1),
            "invalid_relay"),
        ]),
      VectorCase(
        name: "relay-id-of-an-earlier-identity",
        description: [
          "A node whose id is the relay id is in version 1; version 2 drops it and adds a relay record with that",
          "id.",
        ].joined(separator: " "),
        steps: [
          try objects.step("relay-genesis-with-node", genesisWithNode, "accepted"),
          try objects.step(
            "relay-id-of-an-earlier-identity",
            try signed(
              try next(after: genesisWithNode) {
                $0.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
              }, rosterVersion: 1),
            "invalid_relay"),
        ]),
      VectorCase(
        name: "relay-id-taken-by-a-later-identity",
        description: [
          "Version 1 has a relay record; version 2 drops it and adds a node whose id is the relay id."
        ].joined(separator: " "),
        steps: [
          try objects.step("relay-genesis-with-relay", genesisWithRelay, "accepted"),
          try objects.step(
            "relay-id-taken-by-a-later-identity",
            try signed(
              try next(after: genesisWithRelay) {
                $0.identities.append(identity(relayID, .node, fleet.worker))
              },
              rosterVersion: 1),
            "invalid_relay"),
        ]),
    ] + markCases(objects, relayID: relayID)
  }

  /// The identities' relay marks, in the relay group.
  private func markCases(_ objects: VectorObjects, relayID: String) throws -> [VectorCase] {
    func marked(
      _ name: String, _ description: String, expect: String = "invalid_relay_use",
      _ change: (inout RosterDocument) -> Void
    ) throws -> VectorCase {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step(name, try signed(genesis(change), rosterVersion: 0), expect)])
    }
    func worker(_ uses: [RelayUse]) -> (inout RosterDocument) -> Void {
      { $0.identities.append(identity("worker-1", .node, fleet.worker, relay: uses)) }
    }
    return try [
      marked(
        "relay-uses-valid",
        [
          "Every use where it is allowed: route and push on a node, push on the vault node, and client on an",
          "operator-device and a client-device, beside a relay record.",
        ].joined(separator: " "), expect: "accepted"
      ) {
        $0.identities[0].relay = [.push]
        $0.identities += [
          identity("worker-1", .node, fleet.worker, relay: [.route, .push]),
          identity("laptop", .operatorDevice, fleet.operatorKey, relay: [.client]),
          identity("phone", .clientDevice, fleet.operatorPresence, relay: [.client]),
        ]
        $0.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
      },
      marked("relay-uses-empty", "A node whose relay mark is an empty list.", worker([])),
      marked(
        "relay-uses-out-of-order", "A node whose relay mark lists push before route.",
        worker([.push, .route])),
      marked("relay-uses-duplicate", "A node whose relay mark lists push twice.", worker([.push, .push])),
      marked("relay-client-on-agent", "An agent marked client.") {
        $0.identities.append(identity("agent-1", .agent, fleet.operatorKey, relay: [.client]))
      },
      marked("relay-client-on-node", "A node marked client.", worker([.client])),
      marked("relay-push-on-agent", "An agent marked push.") {
        $0.identities.append(identity("agent-1", .agent, fleet.operatorKey, relay: [.push]))
      },
      marked("relay-route-on-vault-node", "The vault node marked route.") {
        $0.identities[0].relay = [.route]
      },
      marked("relay-route-on-operator-device", "An operator-device marked route.") {
        $0.identities.append(identity("laptop", .operatorDevice, fleet.operatorKey, relay: [.route]))
      },
      marked("relay-push-on-console", "The console marked push.") { $0.identities[1].relay = [.push] },
      marked(
        "relay-mark-and-binding-faults",
        "A node marked client and bound to a role the roster does not define: its bindings are checked first.",
        expect: "unknown_role"
      ) {
        var node = identity("worker-1", .node, fleet.worker, relay: [.client])
        node.bindings = [RoleBinding(role: "ghost", scope: nil, expires: nil)]
        $0.identities.append(node)
      },
      marked(
        "relay-mark-and-key-faults",
        [
          "A node marked client whose identity key is the vault node's: its mark is checked before its keys, so",
          "before the relay record and anything after the identities.",
        ].joined(separator: " ")
      ) { $0.identities.append(identity("worker-1", .node, fleet.vaultNode, relay: [.client])) },
    ]
  }

  /// The model gateway's permissions, the route scope and role, the rules that keep a gateway an identity of its own,
  /// and the `serve` relay use: a group of its own.
  private func modelGatewayCases(_ objects: VectorObjects) throws -> [VectorCase] {
    let record = RosterRelay(id: "2b7e4f1c9a0d4e8b6c3f5a1d7e9b0c42", origins: ["https://relay.example.com"])
    func grant(_ permission: String, _ scope: GrantScope = GrantScope(), _ condition: GrantCondition = .none)
      -> Grant
    {
      Grant(permission: permission, scope: scope, condition: condition)
    }
    let gatewayRole = RosterRole(
      name: "model-gateway", builtin: true,
      grants: [grant("node.model.serve"), grant("node.heartbeat"), grant("roster.read")])
    let coordinatorRole = RosterRole(
      name: "coordinator", builtin: true, grants: [grant("node.route"), grant("roster.read")])
    func invoker(_ routes: [String]? = ["fleet-*", "local"]) -> RosterRole {
      RosterRole(
        name: "model-user", builtin: false, grants: [grant("model.invoke", GrantScope(modelRoutes: routes))])
    }
    func bound(
      _ id: String, _ kind: IdentityKind, _ key: SoftwareCompositeSigningKey, _ roles: [String],
      scope: GrantScope? = nil, relay: [RelayUse]? = nil
    ) -> RosterIdentity {
      var identity = identity(id, kind, key, relay: relay)
      identity.bindings = roles.map { RoleBinding(role: $0, scope: scope, expires: nil) }
      return identity
    }
    func single(
      _ name: String, _ description: String, expect: String, _ change: (inout RosterDocument) -> Void
    ) throws -> VectorCase {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step(name, try signed(genesis(change), rosterVersion: 0), expect)])
    }
    /// A node bound to `roles`, as gateway-1.
    func node(_ roles: [String], relay: [RelayUse]? = nil) -> RosterIdentity {
      bound("gateway-1", .node, fleet.worker, roles, relay: relay)
    }
    func sharedRouteAndServe(_ document: inout RosterDocument) {
      document.roles = [coordinatorRole, gatewayRole]
      document.identities.append(node(["coordinator", "model-gateway"]))
    }
    /// A case signed by a development key alone and verified under it.
    func underDevelopment(
      _ name: String, _ description: String, expect: String, _ change: (inout RosterDocument) -> Void
    ) throws -> VectorCase {
      let document = genesis(change)
      var developmentCase = VectorCase(
        name: name, description: description,
        steps: [
          try objects.step(
            name,
            try fleet.sign(
              body: fleet.encode(document), rosterVersion: 0, epoch: document.epoch,
              signers: [.identity(.developmentKey, fleet.developmentKey)]),
            expect)
        ])
      developmentCase.trust = "development"
      developmentCase.developmentKey = fleet.developmentKey.publicKey.rawRepresentation.base64EncodedString()
      return developmentCase
    }
    func vaultNodeServes(_ document: inout RosterDocument) {
      document.roles = [gatewayRole]
      document.identities[0].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
    }
    return try [
      single(
        "model-gateway-role", "The built-in model-gateway role bound to a node.", expect: "accepted"
      ) {
        $0.roles = [gatewayRole]
        $0.identities.append(node(["model-gateway"]))
      },
      single(
        "model-invoke-routes",
        [
          "model.invoke restricted to an exact route, local, and a prefix, fleet-*, bound to an operator-device",
          "and a client-device, one binding narrowing the routes to local.",
        ].joined(separator: " "), expect: "accepted"
      ) {
        $0.roles = [invoker()]
        $0.identities += [
          bound("laptop", .operatorDevice, fleet.operatorKey, ["model-user"]),
          bound(
            "phone", .clientDevice, fleet.operatorPresence, ["model-user"],
            scope: GrantScope(modelRoutes: ["local"])),
        ]
      },
      single(
        "model-usage-read", "model.usage.read on one's own usage, bound to an agent: anyone may hold it.",
        expect: "accepted"
      ) {
        $0.roles = [
          RosterRole(
            name: "usage", builtin: false, grants: [grant("model.usage.read", GrantScope(own: true))])
        ]
        $0.identities.append(bound("agent-1", .agent, fleet.operatorKey, ["usage"]))
      },
      single(
        "model-unknown-permission-with-routes",
        "A grant of model.invoke.batch, a permission this engine does not know, restricted to routes: it loads.",
        expect: "accepted"
      ) {
        $0.roles = [
          RosterRole(
            name: "future", builtin: false,
            grants: [grant("model.invoke.batch", GrantScope(modelRoutes: ["local"]))])
        ]
        $0.identities.append(node(["future"]))
      },
      single(
        "model-invoke-on-node", "model.invoke bound to a node.",
        expect: "device_only_permission_bound_to_non_device"
      ) {
        $0.roles = [invoker()]
        $0.identities.append(node(["model-user"]))
      },
      single(
        "model-invoke-on-console", "model.invoke bound to the console.",
        expect: "device_only_permission_bound_to_non_device"
      ) {
        $0.roles = [invoker()]
        $0.identities[1].bindings = [RoleBinding(role: "model-user", scope: nil, expires: nil)]
      },
      single(
        "model-invoke-on-agent", "model.invoke bound to an agent.",
        expect: "device_only_permission_bound_to_non_device"
      ) {
        $0.roles = [invoker()]
        $0.identities.append(bound("agent-1", .agent, fleet.operatorKey, ["model-user"]))
      },
      single(
        "model-serve-on-device",
        "The model-gateway role, which holds node.model.serve, bound to an operator-device.",
        expect: "node_only_permission_bound_to_non_node"
      ) {
        $0.roles = [gatewayRole]
        $0.identities.append(bound("laptop", .operatorDevice, fleet.operatorKey, ["model-gateway"]))
      },
      single(
        "model-serve-with-condition",
        "node.model.serve granted with the device condition, which no node can meet.",
        expect: "condition_not_allowed"
      ) {
        $0.roles = [
          RosterRole(
            name: "server", builtin: false, grants: [grant("node.model.serve", GrantScope(), .device)])
        ]
      },
      single(
        "model-route-and-serve-shared",
        "A node bound to coordinator and model-gateway, under production trust: one identity may not route and serve.",
        expect: "route_and_serve_shared", sharedRouteAndServe),
      underDevelopment(
        "model-route-and-serve-shared-development",
        [
          "The same node bound to coordinator and model-gateway, signed by a development key alone and verified",
          "under it: development trust lets one identity both route and serve.",
        ].joined(separator: " "), expect: "accepted", sharedRouteAndServe),
      single(
        "model-vault-node-serves", "The vault node bound to model-gateway.", expect: "vault_node_serves",
        vaultNodeServes),
      underDevelopment(
        "model-vault-node-serves-development",
        "The vault node bound to model-gateway, under development trust: a vault node never serves, whatever the trust.",
        expect: "vault_node_serves", vaultNodeServes),
      single(
        "model-vault-node-serves-and-routes",
        [
          "The vault node bound to coordinator and model-gateway, and marked serve beside a relay record: a vault",
          "node serving is reported before the shared identity and the mark.",
        ].joined(separator: " "), expect: "vault_node_serves"
      ) {
        $0.roles = [coordinatorRole, gatewayRole]
        $0.identities[0].bindings = ["coordinator", "model-gateway"].map {
          RoleBinding(role: $0, scope: nil, expires: nil)
        }
        $0.identities[0].relay = [.serve]
        $0.relay = record
      },
      single(
        "model-route-wildcard-inside", "A model_routes entry with * inside the name.",
        expect: "invalid_pattern"
      ) { $0.roles = [invoker(["fle*et"])] },
      single("model-routes-empty", "An empty model_routes list.", expect: "empty_scope_list") {
        $0.roles = [invoker([])]
      },
      single(
        "model-routes-on-usage-read", "model.usage.read restricted to routes, a dimension it does not have.",
        expect: "scope_not_allowed"
      ) {
        $0.roles = [
          RosterRole(
            name: "usage", builtin: false,
            grants: [grant("model.usage.read", GrantScope(modelRoutes: ["local"]))])
        ]
      },
      single(
        "model-routes-binding-not-allowed",
        "The model-gateway role bound to a node narrowed by model_routes, which none of its permissions has.",
        expect: "scope_not_allowed"
      ) {
        $0.roles = [gatewayRole]
        $0.identities.append(
          bound(
            "gateway-1", .node, fleet.worker, ["model-gateway"], scope: GrantScope(modelRoutes: ["local"])))
      },
      single(
        "model-gateway-misspelled", "builtin set on model_gateway, which the engine does not define.",
        expect: "invalid_builtin_role"
      ) {
        var misspelled = gatewayRole
        misspelled.name = "model_gateway"
        $0.roles = [misspelled]
      },
      single(
        "serve-valid",
        [
          "A node marked route, push and serve and one marked serve alone, beside a relay record. Neither holds",
          "node.model.serve: a mark does not need it.",
        ].joined(separator: " "), expect: "accepted"
      ) {
        $0.identities += [
          identity("worker-1", .node, fleet.worker, relay: [.route, .push, .serve]),
          identity("gateway-1", .node, fleet.releaseKey, relay: [.serve]),
        ]
        $0.relay = record
      },
      single(
        "serve-on-vault-node", "The vault node marked serve, beside a relay record.",
        expect: "invalid_relay_use"
      ) {
        $0.identities[0].relay = [.serve]
        $0.relay = record
      },
      single(
        "serve-on-operator-device", "An operator-device marked serve, beside a relay record.",
        expect: "invalid_relay_use"
      ) {
        $0.identities.append(identity("laptop", .operatorDevice, fleet.operatorKey, relay: [.serve]))
        $0.relay = record
      },
      single(
        "serve-on-client-device", "A client-device marked client and serve, beside a relay record.",
        expect: "invalid_relay_use"
      ) {
        $0.identities.append(identity("phone", .clientDevice, fleet.operatorKey, relay: [.client, .serve]))
        $0.relay = record
      },
      single(
        "serve-on-console", "The console marked serve, beside a relay record.", expect: "invalid_relay_use"
      ) {
        $0.identities[1].relay = [.serve]
        $0.relay = record
      },
      single(
        "serve-out-of-order", "A node whose relay mark lists serve before push, beside a relay record.",
        expect: "invalid_relay_use"
      ) {
        $0.identities.append(identity("worker-1", .node, fleet.worker, relay: [.serve, .push]))
        $0.relay = record
      },
    ]
  }

  /// The reserved identity ids and the `:` identity ids may not have: a group of its own.
  private func reservedIDCases(_ objects: VectorObjects) throws -> [VectorCase] {
    func single(
      _ name: String, _ description: String, _ expect: String, _ change: (inout RosterDocument) -> Void
    )
      throws -> VectorCase
    {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step(name, try signed(genesis(change), rosterVersion: 0), expect)])
    }
    func named(_ id: String) -> (inout RosterDocument) -> Void {
      { $0.identities.append(self.identity(id, .node, self.fleet.worker)) }
    }
    return try [
      single(
        "reserved-id-development-key-underscore",
        "A node with the id development_key, the signer the development key's acceptances are logged as.",
        "reserved_name", named("development_key")),
      single(
        "reserved-id-development-key-hyphen",
        "A node with the id development-key, the development key's seal recipient label.", "reserved_name",
        named("development-key")),
      single(
        "reserved-id-other",
        "A node with the id other, the node id metrics give every node past their limit.",
        "reserved_name", named("other")),
      single(
        "reserved-id-other-uppercase", "A node with the id OTHER: ids are compared byte for byte.",
        "accepted",
        named("OTHER")),
      single(
        "reserved-id-twice", "Two nodes with the id other: the repeat is refused before the reserved id.",
        "duplicate_name"
      ) {
        $0.identities += [
          self.identity("other", .node, self.fleet.worker),
          self.identity("other", .node, self.fleet.releaseKey),
        ]
      },
      single(
        "identity-id-relay-audience",
        "A node with the id relay:5f0c8e2a9b7d4c31a6e8f2b0d9c7a514, which would read as a relay's audience.",
        "invalid_name", named("relay:5f0c8e2a9b7d4c31a6e8f2b0d9c7a514")),
      single("identity-id-colon-alone", "A node with the id :.", "invalid_name", named(":")),
      single(
        "reserved-names-outside-identity-ids",
        [
          "The reserved names, and names with a colon, as a tier, a role, an owner, a device class, labels and a",
          "release key id: only identity ids are narrowed.",
        ].joined(separator: " "), "accepted"
      ) {
        $0.tiers = [RosterTier(name: "other", ceremony: .auto)]
        $0.roles = [self.role("development_key", self.readGrant(GrantScope(tiers: ["other"])))]
        var worker = self.identity("worker-1", .node, self.fleet.worker)
        worker.owner = "development-key"
        worker.deviceClass = "mac:studio"
        worker.labels = ["other", "zone:a"]
        worker.bindings = [RoleBinding(role: "development_key", scope: nil, expires: nil)]
        $0.identities.append(worker)
        $0.releaseKeys = [
          RosterReleaseKey(id: "release:1", publicKey: self.fleet.releaseKey.publicKey.rawRepresentation)
        ]
      },
    ]
  }

  /// The minimum engine version against the engine's, by SemVer precedence: a group of its own. Every case names
  /// the engine version it is verified as.
  private func engineVersionCases(_ objects: VectorObjects) throws -> [VectorCase] {
    func requiring(_ minimum: String) throws -> Data {
      try signed(genesis { $0.minimumEngineVersion = minimum }, rosterVersion: 0)
    }
    /// `step` with the versions its refusal names, when it expects the engine to be too old.
    func refusing(_ step: VectorStep, minimum: String, engine: String) -> VectorStep {
      var step = step
      if step.expect == "engine_too_old" {
        step.detail = VectorEngineDetail(minimumEngineVersion: minimum, engineVersion: engine)
      }
      return step
    }
    func single(_ name: String, minimum: String, engine: String, _ expect: String, _ why: String) throws
      -> VectorCase
    {
      let outcome =
        switch expect {
        case "accepted": "accepted"
        case "engine_too_old": "refused, the engine is too old"
        case "unknown_field": "refused, the body has a member this engine does not know"
        default: "refused, the minimum is not a SemVer 2.0.0 version"
        }
      return VectorCase(
        name: name,
        description:
          "minimum_engine_version \"\(minimum)\" on an engine at \(engine): \(outcome). \(why)",
        steps: [
          refusing(try objects.step(name, try requiring(minimum), expect), minimum: minimum, engine: engine)
        ], engineVersion: engine)
    }
    let comparisons: [(String, String, String, String, String)] = [
      ("engine-minimum-equal", "0.2.0", "0.2.0", "accepted", "The minimum is the engine's own version."),
      ("engine-minimum-below", "0.1.9", "0.2.0", "accepted", "The minimum is lower."),
      ("engine-minimum-above", "0.2.1", "0.2.0", "engine_too_old", "The minimum is higher."),
      (
        "engine-minimum-compared-as-numbers", "0.10.0", "0.9.0", "engine_too_old",
        "Minor version 10 is above 9."
      ),
      (
        "engine-minimum-core-number-beyond-64-bits", "100000000000000000000.0.0", "99999999999999999999.0.0",
        "engine_too_old", "A version number has no size limit: 10^20 is above 10^20 - 1."
      ),
      (
        "engine-minimum-pre-release-number-beyond-64-bits", "1.0.0-100000000000000000000",
        "1.0.0-99999999999999999999", "engine_too_old",
        "A numeric pre-release identifier has no size limit and compares as a number."
      ),
      (
        "engine-pre-release-below-its-release", "0.2.0", "0.2.0-dev", "engine_too_old",
        "A pre-release sorts below its release."
      ),
      (
        "engine-release-above-its-pre-release", "0.2.0-dev", "0.2.0", "accepted",
        "A release sorts above its pre-release."
      ),
      (
        "engine-numeric-identifier-below-word", "1.0.0-alpha.1", "1.0.0-alpha.beta", "accepted",
        "A numeric identifier sorts below an alphanumeric one."
      ),
      (
        "engine-word-identifier-above-number", "1.0.0-alpha.beta", "1.0.0-alpha.1", "engine_too_old",
        "An alphanumeric identifier sorts above a numeric one."
      ),
      (
        "engine-release-candidate-below-release", "1.0.0", "1.0.0-rc.1", "engine_too_old",
        "A release candidate sorts below the release."
      ),
      (
        "engine-release-above-release-candidate", "1.0.0-rc.1", "1.0.0", "accepted",
        "The release sorts above its candidate."
      ),
      (
        "engine-minimum-build-metadata", "1.0.0+x", "1.0.0", "accepted",
        "The minimum's build metadata is ignored."
      ),
      (
        "engine-own-build-metadata", "1.0.0", "1.0.0+x", "accepted",
        "The engine's build metadata is ignored."
      ),
      (
        "engine-different-build-metadata", "1.0.0+b", "1.0.0+a", "accepted",
        "Build metadata is ignored on both sides."
      ),
    ]
    let malformed: [(String, String, String)] = [
      ("engine-minimum-two-numbers", "1.2", "It has two numbers."),
      ("engine-minimum-leading-zero", "01.2.3", "A number has a leading zero."),
      ("engine-minimum-empty-pre-release", "1.2.3-", "Its pre-release is empty."),
      ("engine-minimum-v-prefix", "v1.2.3", "It starts with v, as a tag does."),
      ("engine-minimum-empty", "", "It is empty."),
    ]
    /// A newer roster usually raises the minimum for a member this engine does not know, so the minimum is
    /// reported first.
    func unknownMember(_ name: String, minimum: String, _ expect: String, _ why: String) throws -> VectorCase
    {
      let known = try fleet.encode(genesis { $0.minimumEngineVersion = minimum })
      let body = Data(#"{"future_rule":true,"#.utf8) + known.dropFirst()
      return VectorCase(
        name: name,
        description:
          "A member this engine does not know, with minimum_engine_version \"\(minimum)\" on an engine at 0.2.0. "
          + why,
        steps: [
          refusing(
            try objects.step(name, try signed(body: body), expect), minimum: minimum, engine: "0.2.0")
        ], engineVersion: "0.2.0")
    }
    let first = try requiring("0.1.0")
    return try comparisons.map { name, minimum, engine, expect, why in
      try single(name, minimum: minimum, engine: engine, expect, why)
    }
      + malformed.map { name, minimum, why in
        try single(name, minimum: minimum, engine: "9.0.0", "invalid_engine_version", why)
      } + [
        try unknownMember(
          "engine-unknown-member-minimum-above", minimum: "0.3.0", "engine_too_old",
          "The engine is too old, which is reported before the member."),
        try unknownMember(
          "engine-unknown-member-minimum-met", minimum: "0.2.0", "unknown_field",
          "The minimum is met, so the member is reported."),
        VectorCase(
          name: "engine-minimum-raised-above",
          description: [
            "Version 1 with minimum_engine_version 0.1.0 is accepted by an engine at 0.2.0; version 2 raises it to",
            "0.3.0 and is refused, the engine is too old.",
          ].joined(separator: " "),
          steps: [
            try objects.step("engine-first", first, "accepted"),
            refusing(
              try objects.step(
                "engine-minimum-raised-above",
                try signed(try next(after: first) { $0.minimumEngineVersion = "0.3.0" }, rosterVersion: 1),
                "engine_too_old"), minimum: "0.3.0", engine: "0.2.0"),
          ], engineVersion: "0.2.0"),
      ]
  }

  /// Relay marks need the roster's relay record: added after the relay group, so a group of its own.
  private func relayRecordCases(_ objects: VectorObjects) throws -> [VectorCase] {
    let record = RosterRelay(id: "8d3b6f1e0a2c4e7f9b5d1c3a7e0f2b64", origins: ["https://relay.example.com"])
    func single(_ name: String, _ description: String, _ document: RosterDocument, _ expect: String) throws
      -> VectorCase
    {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step(name, try signed(document, rosterVersion: 0), expect)])
    }
    func markedRoute(_ document: inout RosterDocument) {
      document.identities.append(identity("worker-1", .node, fleet.worker, relay: [.route]))
    }
    // An identity of a kind each use is allowed on, marked with it.
    let uses: [(String, (inout RosterDocument) -> Void)] = [
      (
        "client",
        { $0.identities.append(identity("laptop", .operatorDevice, fleet.operatorKey, relay: [.client])) }
      ),
      ("route", markedRoute),
      ("push", { $0.identities[0].relay = [.push] }),
    ]
    let perUse = try uses.flatMap { use, mark in
      [
        try single(
          "relay-record-missing-for-\(use)", "An identity marked \(use) in a roster with no relay record.",
          genesis(mark), "invalid_relay_use"),
        try single(
          "relay-record-present-for-\(use)", "The same identity marked \(use), beside a relay record.",
          genesis {
            mark(&$0)
            $0.relay = record
          }, "accepted"),
      ]
    }
    func markEveryUse(_ document: inout RosterDocument) {
      for (_, mark) in uses { mark(&document) }
    }
    let marked = try signed(
      genesis {
        markEveryUse(&$0)
        $0.relay = record
      }, rosterVersion: 0)
    return try perUse + [
      VectorCase(
        name: "relay-record-dropped-marks-kept",
        description: [
          "Version 1 has a relay record and a mark of each use; version 2 drops the record and keeps every",
          "mark.",
        ].joined(separator: " "),
        steps: [
          try objects.step("relay-record-marked-genesis", marked, "accepted"),
          try objects.step(
            "relay-record-dropped-marks-kept",
            try signed(try next(after: marked) { markEveryUse(&$0) }, rosterVersion: 1), "invalid_relay_use"),
        ]),
      VectorCase(
        name: "relay-record-dropped-marks-cleared",
        description: [
          "Version 1 has a relay record and a mark of each use; version 2 drops the record and clears every",
          "mark.",
        ].joined(separator: " "),
        steps: [
          try objects.step("relay-record-marked-genesis", marked, "accepted"),
          try objects.step(
            "relay-record-dropped-marks-cleared",
            try signed(
              try next(after: marked) {
                markEveryUse(&$0)
                for index in $0.identities.indices { $0.identities[index].relay = nil }
              }, rosterVersion: 1),
            "accepted"),
        ]),
      single(
        "relay-record-missing-and-earlier-fault",
        [
          "The vault node with a label of two words, then a node marked route, in a roster with no relay record:",
          "the earlier identity is checked first.",
        ].joined(separator: " "),
        genesis {
          $0.identities[0].labels = ["two words"]
          markedRoute(&$0)
        }, "invalid_name"),
      single(
        "relay-record-missing-and-later-fault",
        [
          "A node marked route, then an operator-device with a label of two words, in a roster with no relay",
          "record: the marked identity is refused first.",
        ].joined(separator: " "),
        genesis {
          markedRoute(&$0)
          var laptop = identity("laptop", .operatorDevice, fleet.operatorKey)
          laptop.labels = ["two words"]
          $0.identities.append(laptop)
        }, "invalid_relay_use"),
      single(
        "relay-record-malformed-beside-mark",
        [
          "A node marked route beside a relay record whose origin has port 443: a record that is there carries",
          "the marks, and is refused as itself.",
        ].joined(separator: " "),
        genesis {
          markedRoute(&$0)
          $0.relay = RosterRelay(id: record.id, origins: ["https://relay.example.com:443"])
        }, "invalid_relay"),
      single(
        "relay-record-present-and-mark-fault",
        "The vault node marked route, beside a relay record: a mark's own rules hold with the record there.",
        genesis {
          $0.identities[0].relay = [.route]
          $0.relay = record
        }, "invalid_relay_use"),
    ] + markFaultsBeside(record, objects)
  }

  /// The relay group's mark faults again, each beside a relay record, so that each is refused by the mark's own
  /// rules rather than by the record rule alone. The vault node marked route is
  /// `relay-record-present-and-mark-fault`.
  private func markFaultsBeside(_ record: RosterRelay, _ objects: VectorObjects) throws -> [VectorCase] {
    func beside(_ name: String, _ description: String, _ change: (inout RosterDocument) -> Void) throws
      -> VectorCase
    {
      let name = "relay-record-present-and-" + name
      return VectorCase(
        name: name, description: description + ", beside a relay record.",
        steps: [
          try objects.step(
            name,
            try signed(
              genesis {
                change(&$0)
                $0.relay = record
              }, rosterVersion: 0), "invalid_relay_use")
        ])
    }
    func worker(_ uses: [RelayUse]) -> (inout RosterDocument) -> Void {
      { $0.identities.append(identity("worker-1", .node, fleet.worker, relay: uses)) }
    }
    return try [
      beside("uses-empty", "A node whose relay mark is an empty list", worker([])),
      beside(
        "uses-out-of-order", "A node whose relay mark lists push before route", worker([.push, .route])),
      beside("uses-duplicate", "A node whose relay mark lists push twice", worker([.push, .push])),
      beside("client-on-agent", "An agent marked client") {
        $0.identities.append(identity("agent-1", .agent, fleet.operatorKey, relay: [.client]))
      },
      beside("client-on-node", "A node marked client", worker([.client])),
      beside("push-on-agent", "An agent marked push") {
        $0.identities.append(identity("agent-1", .agent, fleet.operatorKey, relay: [.push]))
      },
      beside("route-on-operator-device", "An operator-device marked route") {
        $0.identities.append(identity("laptop", .operatorDevice, fleet.operatorKey, relay: [.route]))
      },
      beside("push-on-console", "The console marked push") { $0.identities[1].relay = [.push] },
      beside(
        "mark-and-key-faults",
        "A node marked client whose identity key is the vault node's: its mark is checked before its keys"
      ) { $0.identities.append(identity("worker-1", .node, fleet.vaultNode, relay: [.client])) },
    ]
  }

  /// At most 256 identities carry a relay mark, whatever their status or expiry. Beside the vault node's push, a
  /// worker's route and an operator-device's client, the other marks are on client devices, the smallest identities
  /// a mark is allowed on.
  private func relayMarkLimitCases(_ objects: VectorObjects) throws -> [VectorCase] {
    let record = RosterRelay(id: "c4e1a7d09f2b4683b5e0d8a6f1c3e927", origins: ["https://relay.example.com"])
    let deviceKeys = try (0..<254).map { _ in try SoftwareCompositeSigningKey() }
    func device(_ index: Int) -> RosterIdentity {
      identity("device-\(index)", .clientDevice, deviceKeys[index], relay: [.client])
    }
    /// The relay record and a mark of each use, then client devices marked client: `devices` + 3 marks.
    func marked(devices: Int) -> (inout RosterDocument) -> Void {
      { document in
        document.identities[0].relay = [.push]
        document.identities += [
          identity("worker-1", .node, fleet.worker, relay: [.route]),
          identity("laptop", .operatorDevice, fleet.operatorKey, relay: [.client]),
        ]
        document.identities += (0..<devices).map(device)
        document.relay = record
      }
    }
    func single(_ name: String, _ description: String, _ document: RosterDocument, _ expect: String) throws
      -> VectorCase
    {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step(name, try signed(document, rosterVersion: 0), expect)])
    }
    let atLimit = try signed(genesis(marked(devices: 253)), rosterVersion: 0)
    return try [
      VectorCase(
        name: "relay-marks-at-limit",
        description: [
          "256 marked identities: the vault node marked push, a node marked route, an operator-device and 253",
          "client devices marked client.",
        ].joined(separator: " "),
        steps: [try objects.step("relay-marks-at-limit", atLimit, "accepted")]),
      single(
        "relay-marks-over-limit",
        "257 marked identities: one more client device marked client than the limit.",
        genesis(marked(devices: 254)), "invalid_relay_use"),
      single(
        "relay-marks-over-limit-counting-inactive",
        [
          "257 marked identities, of which one client device is revoked, one suspended and one past its expiry:",
          "every mark counts, whatever its identity's status or expiry.",
        ].joined(separator: " "),
        genesis {
          marked(devices: 254)(&$0)
          let first = $0.identities.count - 254
          $0.identities[first].status = .revoked
          $0.identities[first + 1].status = .suspended
          $0.identities[first + 2].expires = Fixture.now - 1
        }, "invalid_relay_use"),
      VectorCase(
        name: "relay-marks-revoked-mark-cleared",
        description: [
          "Version 1 has 256 marked identities; version 2 revokes a marked client device, clears its mark and",
          "adds another client device marked client: 256 marks beside a revoked identity with none.",
        ].joined(separator: " "),
        steps: [
          try objects.step("relay-marks-at-limit", atLimit, "accepted"),
          try objects.step(
            "relay-marks-revoked-mark-cleared",
            try signed(
              try next(after: atLimit) {
                marked(devices: 254)(&$0)
                let revoked = $0.identities.count - 254
                $0.identities[revoked].status = .revoked
                $0.identities[revoked].relay = nil
              }, rosterVersion: 1),
            "accepted"),
        ]),
    ]
  }

  /// An identity of `kind`, with the capacity caps a node needs.
  private func identity(
    _ id: String, _ kind: IdentityKind, _ key: SoftwareCompositeSigningKey, relay: [RelayUse]? = nil
  ) -> RosterIdentity {
    RosterIdentity(
      id: id, kind: kind, owner: "operator",
      identityKey: RosterPublicKey(
        publicKey: key.publicKey.rawRepresentation,
        protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
      presenceKey: nil, deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil,
      capacityCaps: kind == .node ? CapacityCaps(memoryBytes: 68_719_476_736, cpuMillis: 16_000) : nil,
      relay: relay)
  }

  /// Scheduling bounds: added after the file's other cases, so verified against an anchor of their own.
  private func anchoredCases(_ objects: VectorObjects) throws -> [VectorCase] {
    let genesisBody = try fleet.encode(genesis())
    func single(_ name: String, _ description: String, _ object: Data, _ expect: String) throws -> VectorCase
    {
      VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    return try [
      single(
        "valid-scheduling-bounds",
        "Scheduling bounds for some settings, one pinned with min equal to max, and the retry back-off.",
        try signed(
          genesis {
            $0.scheduling = SchedulingBounds(
              offerTimeoutSeconds: TuningBound(min: 30, max: 300),
              nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300),
              nodeLostAfterSeconds: TuningBound(min: 120, max: 900),
              queuedLimit: TuningBound(min: 20, max: 20),
              retryBackoffSeconds: BackoffBound(min: 10, max: 3600, maxSteps: 3))
          }, rosterVersion: 0),
        "accepted"),
      single(
        "invalid-scheduling-bounds", "A queued_limit bound whose min is above its max.",
        try signed(
          genesis { $0.scheduling = SchedulingBounds(queuedLimit: TuningBound(min: 5, max: 4)) },
          rosterVersion: 0),
        "invalid_scheduling_bounds"),
      single(
        "scheduling-bounds-without-a-liveness-pair",
        "node_lost_after_seconds can be at most 300 while node_suspect_after_seconds is at least 300.",
        try signed(
          genesis {
            $0.scheduling = SchedulingBounds(
              nodeSuspectAfterSeconds: TuningBound(min: 300, max: 600),
              nodeLostAfterSeconds: TuningBound(min: 120, max: 300))
          }, rosterVersion: 0),
        "invalid_scheduling_bounds"),
      single(
        "scheduling-bounds-unknown-setting", "A scheduling bound for a setting this engine does not know.",
        try signed(
          body: Data(#"{"scheduling":{"offer_timeout":{"max":2,"min":1}},"#.utf8) + genesisBody.dropFirst()),
        "unknown_field"),
    ]
  }

  private func cases(_ objects: VectorObjects) throws -> [VectorCase] {
    let genesisObject = try signed(genesis(), rosterVersion: 0)
    let nextObject = try signed(try next(after: genesisObject), rosterVersion: 1)
    let parsedNext = try SignedObject(parsing: nextObject)
    let genesisBody = try fleet.encode(genesis())
    let sharedID = SignedObjectHeader.newUniqueID()
    let unknownFieldNext =
      Data(#"{"future_rule":true,"#.utf8) + (try fleet.encode(try next(after: genesisObject))).dropFirst()
    let deep = #"{"a":"# + String(repeating: "[", count: 64) + String(repeating: "]", count: 64) + "}"

    func single(_ name: String, _ description: String, _ object: Data, _ expect: String) throws -> VectorCase
    {
      VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    func afterGenesis(_ name: String, _ description: String, _ object: Data, _ expect: String) throws
      -> VectorCase
    {
      VectorCase(
        name: name, description: description,
        steps: [
          try objects.step("genesis", genesisObject, "accepted"), try objects.step(name, object, expect),
        ])
    }
    func tiny(_ name: String, _ description: String, _ body: String, _ expect: String) throws -> VectorCase {
      try single(name, description, try signed(body: Data(body.utf8)), expect)
    }

    return try [
      single(
        "valid-genesis", "First roster: the anchored vault node and console.", genesisObject, "accepted"),
      afterGenesis(
        "valid-next", "Version 2, chained to the genesis roster and signed by its vault node and console.",
        nextObject, "accepted"),
      afterGenesis(
        "chain-break", "Version 2 whose previous_hash is not the genesis roster's content hash.",
        try signed(
          try next(after: genesisObject) { $0.previousHash = Data(repeating: 0, count: 32) }, rosterVersion: 1
        ),
        "chain_broken"),
      afterGenesis(
        "not-based-on-current-roster", "Version 2 whose header names roster version 0 instead of 1.",
        try signed(try next(after: genesisObject), rosterVersion: 0), "not_based_on_current_roster"),
      VectorCase(
        name: "rollback-replayed", description: "The genesis roster object again after version 2.",
        steps: [
          objects.step("genesis", genesisObject, "accepted"), objects.step("next", nextObject, "accepted"),
          objects.step("genesis", genesisObject, "replayed"),
        ]),
      VectorCase(
        name: "rollback-version",
        description:
          "A newly signed roster with body version 1, chained to version 2 and naming it in the header.",
        steps: [
          objects.step("genesis", genesisObject, "accepted"), objects.step("next", nextObject, "accepted"),
          objects.step(
            "rollback-version", try signed(try next(after: nextObject) { $0.version = 1 }, rosterVersion: 2),
            "version_not_increasing"),
        ]),
      single(
        "header-mismatch", "Body epoch 2 under a header epoch of 1.",
        try signed(body: fleet.encode(genesis { $0.epoch = 2 }), epoch: 1), "header_mismatch"),
      single(
        "invalid-genesis", "A first roster with version 2.",
        try signed(genesis { $0.version = 2 }, rosterVersion: 0),
        "invalid_genesis"),
      single(
        "anchor-mismatch", "The console's presence key in the body is not the anchored one.",
        try signed(
          genesis {
            $0.identities[1].presenceKey?.publicKey = fleet.operatorPresence.publicKey.rawRepresentation
          },
          rosterVersion: 0),
        "anchor_mismatch"),
      single(
        "anchor-vault-node-not-active", "The anchored vault node is suspended in the first roster.",
        try signed(genesis { $0.identities[0].status = .suspended }, rosterVersion: 0), "anchor_not_active"),
      single(
        "anchor-console-not-active", "The anchored console is suspended in the first roster.",
        try signed(genesis { $0.identities[1].status = .suspended }, rosterVersion: 0), "anchor_not_active"),
      afterGenesis(
        "no-active-vault-node", "Version 2 suspends its only vault node, so no roster could follow it.",
        try signed(try next(after: genesisObject) { $0.identities[0].status = .suspended }, rosterVersion: 1),
        "no_active_vault_node"),
      afterGenesis(
        "no-active-console",
        "Version 2 removes the only console's presence key, so no roster could follow it.",
        try signed(try next(after: genesisObject) { $0.identities[1].presenceKey = nil }, rosterVersion: 1),
        "no_active_console"),
      single(
        "invalid-vault-node", "vault_nodes names console-1, which is not a node.",
        try signed(genesis { $0.vaultNodes.append("console-1") }, rosterVersion: 0), "invalid_vault_node"),
      tiny(
        "duplicate-member-name", "The member \"epoch\" twice.", #"{"epoch":1,"epoch":1}"#,
        "duplicate_member_name"),
      tiny(
        "escaped-duplicate-member-name", "The member \"epoch\" twice, once with an escaped letter.",
        #"{"epoch":1,"epoch":1}"#, "duplicate_member_name"),
      tiny(
        "non-ascii-member-name", "A member name with an escaped non-ASCII letter.", #"{"époque":1}"#,
        "non_ascii_member_name"),
      tiny("non-integer-number", "The version written as 1.0.", #"{"version":1.0}"#, "non_integer_number"),
      tiny(
        "lone-surrogate", "A string holding an unpaired surrogate escape.", #"{"a":"\ud800"}"#,
        "malformed_body"),
      tiny("nesting-too-deep", "Arrays nested 65 levels deep.", deep, "malformed_body"),
      single(
        "body-with-bom", "A body starting with a UTF-8 byte-order mark.",
        try signed(body: Data([0xEF, 0xBB, 0xBF]) + Data("{}".utf8)), "malformed_body"),
      single(
        "unknown-field", "Genesis body with a member this engine does not know.",
        try signed(body: Data(#"{"future_rule":true,"#.utf8) + genesisBody.dropFirst()), "unknown_field"),
      single(
        "integer-out-of-range", "Epoch 2^53, above the I-JSON limit.",
        try signed(genesis { $0.epoch = 1 << 53 }, rosterVersion: 0), "integer_out_of_range"),
      single(
        "duplicate-public-key", "The console's identity key equals its presence key.",
        try signed(
          genesis {
            $0.identities[1].identityKey.publicKey = fleet.consolePresence.publicKey.rawRepresentation
          }, rosterVersion: 0),
        "duplicate_key"),
      single(
        "malformed-key", "The console's identity key is 16 bytes.",
        try signed(
          genesis { $0.identities[1].identityKey.publicKey = Data(repeating: 1, count: 16) }, rosterVersion: 0
        ),
        "malformed_key"),
      single(
        "unsupported-minimum-suite", "minimum_suite 2, which this engine does not implement.",
        try signed(genesis { $0.minimumSuite = 2 }, rosterVersion: 0), "unsupported_minimum_suite"),
      single(
        "invalid-name", "A label with a space.",
        try signed(genesis { $0.identities[0].labels = ["two words"] }, rosterVersion: 0), "invalid_name"),
      single(
        "duplicate-name", "vault-1 listed twice in vault_nodes.",
        try signed(genesis { $0.vaultNodes.append("vault-1") }, rosterVersion: 0), "duplicate_name"),
      single(
        "unknown-role", "vault-1 bound to a role the roster does not define.",
        try signed(
          genesis { $0.identities[0].bindings = [RoleBinding(role: "ghost", scope: nil, expires: nil)] },
          rosterVersion: 0),
        "unknown_role"),
      single(
        "unknown-tier", "A grant scoped to a tier the roster does not define.",
        try signed(
          genesis { $0.roles = [role("reader", readGrant(GrantScope(tiers: ["unlisted"])))] },
          rosterVersion: 0),
        "unknown_tier"),
      single(
        "invalid-pattern", "A repository pattern with * before the end.",
        try signed(
          genesis { $0.roles = [role("reader", readGrant(GrantScope(repos: ["a*b"])))] }, rosterVersion: 0),
        "invalid_pattern"),
      single(
        "empty-scope-list", "An empty repository list.",
        try signed(
          genesis { $0.roles = [role("reader", readGrant(GrantScope(repos: [])))] }, rosterVersion: 0),
        "empty_scope_list"),
      single(
        "invalid-builtin-role", "builtin set on a role the engine does not define.",
        try signed(
          genesis { $0.roles = [role("custom", readGrant(GrantScope()), builtin: true)] }, rosterVersion: 0),
        "invalid_builtin_role"),
      single(
        "console-only-permission-bound-remotely", "vault.unseal granted to the vault node, not a console.",
        try signed(
          genesis {
            $0.roles = [
              role("unsealer", Grant(permission: "vault.unseal", scope: GrantScope(), condition: .console))
            ]
            $0.identities[0].bindings = [RoleBinding(role: "unsealer", scope: nil, expires: nil)]
          }, rosterVersion: 0),
        "console_only_permission_bound_remotely"),
      single(
        "valid-caps-and-worker",
        "Node capacity caps with every field, and the built-in worker role bound to the vault node.",
        try signed(
          genesis {
            $0.roles = [
              RosterRole(
                name: "worker", builtin: true,
                grants: ["node.jobs.run", "node.heartbeat", "node.results.report"].map {
                  Grant(permission: $0, scope: GrantScope(), condition: .none)
                })
            ]
            $0.identities[0].bindings = [
              RoleBinding(role: "worker", scope: GrantScope(jobClasses: ["build-*"]), expires: nil)
            ]
            $0.identities[0].capacityCaps = CapacityCaps(
              memoryBytes: 68_719_476_736, cpuMillis: 16_000, gpus: 1, macosVMSlots: 2)
          }, rosterVersion: 0),
        "accepted"),
      single(
        "invalid-name-wildcard-label", "A label containing *, which scope patterns could not match exactly.",
        try signed(genesis { $0.identities[0].labels = ["gpu*"] }, rosterVersion: 0), "invalid_name"),
      single(
        "invalid-scope", "A grant scope with own set to false.",
        try signed(
          genesis { $0.roles = [role("reader", readGrant(GrantScope(own: false)))] }, rosterVersion: 0),
        "invalid_scope"),
      single(
        "scope-not-allowed", "node.heartbeat scoped by job class, which that permission does not have.",
        try signed(
          genesis {
            $0.roles = [
              role(
                "beater",
                Grant(
                  permission: "node.heartbeat", scope: GrantScope(jobClasses: ["build"]), condition: .none))
            ]
          }, rosterVersion: 0),
        "scope_not_allowed"),
      single(
        "node-only-permission-bound-to-non-node", "node.jobs.run granted to the console.",
        try signed(
          genesis {
            $0.roles = [
              role("runner", Grant(permission: "node.jobs.run", scope: GrantScope(), condition: .none))
            ]
            $0.identities[1].bindings = [RoleBinding(role: "runner", scope: nil, expires: nil)]
          }, rosterVersion: 0),
        "node_only_permission_bound_to_non_node"),
      single(
        "invalid-capacity-caps", "Capacity caps on the console, which is not a node.",
        try signed(
          genesis { $0.identities[1].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: 1) },
          rosterVersion: 0),
        "invalid_capacity_caps"),
      single(
        "condition-not-allowed", "node.heartbeat granted with the device condition, which no node can meet.",
        try signed(
          genesis {
            $0.roles = [
              role("beater", Grant(permission: "node.heartbeat", scope: GrantScope(), condition: .device))
            ]
          }, rosterVersion: 0),
        "condition_not_allowed"),
      single(
        "missing-capacity-caps", "The vault node's caps lack cpu_millis.",
        try signed(
          genesis { $0.identities[0].capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: nil) },
          rosterVersion: 0),
        "missing_capacity_caps"),
      single(
        "binding-scope-not-allowed",
        "The worker role bound to the vault node narrowed by own, which no node permission has.",
        try signed(
          genesis {
            $0.roles = [
              RosterRole(
                name: "worker", builtin: true,
                grants: ["node.jobs.run", "node.heartbeat", "node.results.report"].map {
                  Grant(permission: $0, scope: GrantScope(), condition: .none)
                })
            ]
            $0.identities[0].bindings = [
              RoleBinding(role: "worker", scope: GrantScope(own: true), expires: nil)
            ]
          }, rosterVersion: 0),
        "scope_not_allowed"),
      afterGenesis(
        "non-vault-signer", "Version 2 signed by console-1's identity key; console-1 is not in vault_nodes.",
        try signed(
          try next(after: genesisObject), rosterVersion: 1,
          signers: [
            .identity(.rosterKey("console-1"), fleet.console),
            .presence(.rosterKey("console-1"), fleet.consolePresence),
          ]),
        "signers_not_authorized"),
      single(
        "development-signed", "A first roster signed by a development key alone.",
        try fleet.sign(
          body: genesisBody, rosterVersion: 0, epoch: 1,
          signers: [.identity(.developmentKey, fleet.developmentKey)]),
        "development_signer_not_accepted"),
      VectorCase(
        name: "stripped-console-then-genuine",
        description:
          "Version 2 with its console signature removed, then the genuine version 2, which is accepted.",
        steps: [
          objects.step("genesis", genesisObject, "accepted"),
          objects.step(
            "next-without-console", reframe(parsedNext, signatures: [parsedNext.signatures[0]]),
            "signer_list_mismatch"),
          objects.step("next", nextObject, "accepted"),
        ]),
      VectorCase(
        name: "refused-roster-records-nothing",
        description: [
          "Version 2 refused for an unknown field after passing the signed-object checks, then a different",
          "version 2 with the same signer and unique id, which is accepted: the refusal recorded nothing.",
        ].joined(separator: " "),
        steps: [
          objects.step("genesis", genesisObject, "accepted"),
          objects.step(
            "next-unknown-field", try signed(body: unknownFieldNext, rosterVersion: 1, uniqueID: sharedID),
            "unknown_field"),
          objects.step(
            "next-same-unique-id",
            try signed(
              body: fleet.encode(try next(after: genesisObject) { $0.minimumEngineVersion = "0.1.1" }),
              rosterVersion: 1,
              uniqueID: sharedID),
            "accepted"),
        ]),
    ]
  }
}
