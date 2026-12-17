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

@Test(.timeLimit(.minutes(1))) func rosterVectorsCoverEveryReachableRosterRejection() throws {
  let expected = Set(try RosterVectorFile.load().cases.flatMap { $0.steps.map(\.expect) })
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
  .unsupportedMinimumSuite, .invalidName, .duplicateName, .unknownRole, .unknownTier, .invalidPattern,
  .emptyScopeList, .invalidBuiltinRole, .malformedKey, .duplicateKey, .invalidVaultNode,
  .consoleOnlyPermissionBoundRemotely, .noActiveVaultNode, .noActiveConsole, .invalidScope, .scopeNotAllowed,
  .nodeOnlyPermissionBoundToNonNode, .missingCapacityCaps, .invalidCapacityCaps, .conditionNotAllowed,
  .invalidSchedulingBounds,
]

private func isRosterLevel(_ rejection: RosterRejection) -> Bool {
  switch rejection {
  case .object: false
  case .notBasedOnCurrentRoster, .signersNotAuthorized, .trustModeMismatch, .genesisNotAnchored,
    .anchorMismatch,
    .anchorNotActive, .malformedBody, .duplicateMemberName, .nonASCIIMemberName, .nonIntegerNumber,
    .unknownField,
    .integerOutOfRange, .headerMismatch, .epochRegressed, .invalidGenesis, .versionNotIncreasing,
    .chainBroken,
    .unsupportedMinimumSuite, .invalidName, .duplicateName, .unknownRole, .unknownTier, .invalidPattern,
    .emptyScopeList, .invalidBuiltinRole, .malformedKey, .duplicateKey, .invalidVaultNode,
    .consoleOnlyPermissionBoundRemotely, .noActiveVaultNode, .noActiveConsole, .invalidScope,
    .scopeNotAllowed, .nodeOnlyPermissionBoundToNonNode, .missingCapacityCaps, .invalidCapacityCaps,
    .conditionNotAllowed, .invalidSchedulingBounds:
    true
  }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeRosterVectors() throws {
  // Two parts, each kept while its cases are unchanged: the cases with the file's anchor, and those added
  // later with their own, so adding a case never re-signs the others.
  let existing = try? RosterVectorFile.load()
  let shared = try kept(existing?.part(anchored: false), else: try RosterVectorGenerator().file())
  let anchored = try kept(existing?.part(anchored: true), else: try RosterVectorGenerator().anchoredFile())
  try write(try shared.merged(with: anchored), to: RosterVectorFile.url)
}

/// A case with its own anchor names only objects no case under the file's anchor names, so each part can be
/// kept or regenerated alone.
@Test(.timeLimit(.minutes(1))) func rosterVectorCasesWithTheirOwnAnchorShareNoObjects() throws {
  let file = try RosterVectorFile.load()
  let shared = file.part(anchored: false)
  let anchored = file.part(anchored: true)
  #expect(!anchored.cases.isEmpty)
  #expect(Set(shared.objects.keys).isDisjoint(with: anchored.objects.keys))
  #expect(Set(shared.objects.keys).union(anchored.objects.keys) == Set(file.objects.keys))
  for vectorCase in anchored.cases {
    #expect(
      vectorCase.genesisAnchor?.vaultNodeKey != file.verifier.genesisAnchor.vaultNodeKey, "\(vectorCase.name)"
    )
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
    }
    return copy
  }

  /// The cases verified against an anchor of their own, or against the file's, with the objects they name.
  func part(anchored: Bool) -> RosterVectorFile {
    var copy = self
    copy.cases = cases.filter { ($0.genesisAnchor != nil) == anchored }
    let named = Set(copy.cases.flatMap { $0.steps.map(\.object) })
    copy.objects = objects.filter { named.contains($0.key) }
    return copy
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
      let rosterVerifier = RosterVerifier(
        fleetID: settings.fleetID, audiences: Set(settings.audiences),
        trust: .production(genesisAnchor: anchor),
        consoleOnlyPermissions: Set(settings.consoleOnlyPermissions), clock: ManualClock(settings.now),
        replayStore: InMemoryReplayStore())
      var current: VerifiedRoster?
      var highestEpochSeen: UInt64 = 0
      for (index, step) in vectorCase.steps.enumerated() {
        let encoded = try object(step.object)
        var result = "accepted"
        var contentHash: String?
        do {
          let roster = try rosterVerifier.verify(
            encoded, current: current, highestEpochSeen: highestEpochSeen)
          contentHash = roster.contentHash.hex
          current = roster
          highestEpochSeen = max(highestEpochSeen, roster.document.epoch)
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

  init() throws { fleet = try RosterFixture() }

  /// The cases added after the file's anchor was fixed, each verified against this generator's own anchor.
  func anchoredFile() throws -> RosterVectorFile {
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

  func file() throws -> RosterVectorFile {
    let objects = VectorObjects()
    let cases = try cases(objects)
    return RosterVectorFile(
      description: [
        "Roster test vectors (docs/spec/signed-object.md, Rosters; docs/spec/roster.md). Production trust with",
        "the enrollment anchor below. Run each case with a fresh replay store, no current roster and a highest",
        "epoch seen of 0; every accepted step becomes the current roster and raises the highest epoch seen to",
        "its epoch. Each step names a base64 entry in objects and expects \"accepted\" or a rejection reason.",
        "Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: RosterVectorVerifier(
        fleetID: Fixture.fleet, audiences: ["fleet"], now: Fixture.now,
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString())),
      objects: objects.byName, cases: cases)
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
