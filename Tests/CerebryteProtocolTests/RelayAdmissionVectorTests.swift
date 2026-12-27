import CerebryteProtocol
import Foundation
import Testing

// Relay admission vectors (spec/vectors/relay-admission.json): a production holder at roster version 2, a
// development group, and groups appended since, each with a chain of its own. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func relayAdmissionVectorsVerifyAsSpecified() throws {
  #expect(try RelayAdmissionVectorFile.load().mismatches() == [])
}

/// Every reason a holder can reach from a vector has one. `replayed` itself needs a recorded record the holder no
/// longer holds, which only dropping it gives; the replay store's own failures need a failing store; the structural
/// signed-object reasons are the signed-object vectors'.
@Test(.timeLimit(.minutes(1))) func relayAdmissionVectorsCoverEveryReachableRejection() throws {
  let file = try RelayAdmissionVectorFile.load()
  let steps = (file.cases + file.groups.flatMap(\.cases)).flatMap(\.steps)
  let expected = Set(steps.map(\.expect))
  let elsewhere: [SignedObjectRejection] = [
    .replayed, .replayStoreUnavailable, .notRecorded, .checkedByAnotherVerifier, .malformed,
    .unsupportedProtocolVersion, .protocolVersionBelowFloor, .signerListMismatch, .unknownSuite,
    .suiteBelowFloor,
    .unsupportedSignerReference, .bodyDigestMismatch, .signerExpired,
  ]
  for reason in everyRelayAdmissionRejection
  where !elsewhere.map(RelayAdmissionRejection.object).contains(reason) {
    #expect(expected.contains(reason.reason), "no vector for \(reason.reason)")
  }
  #expect(expected.isSuperset(of: ["accepted", "repeat"]))
  #expect(steps.allSatisfy { ($0.alert == nil) == ["accepted", "repeat"].contains($0.expect) })
  #expect(Set(steps.compactMap(\.alert)) == [true, false])
  #expect(file.cases.contains { $0.trust == "development" && $0.steps.contains { $0.expect == "accepted" } })
  #expect(file.cases.contains { $0.held != nil })
  #expect(file.projections.contains { $0.ids.isEmpty })
  #expect(file.projections.contains { !$0.ids.isEmpty })
}

/// Every rejection: each signed-object and body reason, and each other case once. `ordinal` is an exhaustive switch,
/// so a case added to ``RelayAdmissionRejection`` stops the build until it has the next ordinal, and the test below
/// fails until it is listed here.
let everyRelayAdmissionRejection: [RelayAdmissionRejection] =
  SignedObjectRejection.allCases.map(RelayAdmissionRejection.object)
  + StrictJSONBodyError.allCases.map(RelayAdmissionRejection.body) + [
    .trustModeMismatch, .noRelay, .signersNotAuthorized, .bodyTooLarge, .tooManyIdentities, .invalidName,
    .duplicateName, .identitiesNotSorted, .malformedKey, .invalidRelayUse, .rosterNotCurrent, .rosterMismatch,
    .admissionMismatch, .admissionConflict, .staleAdmission,
  ]

private func ordinal(_ rejection: RelayAdmissionRejection) -> Int {
  switch rejection {
  case .object: 0
  case .body: 1
  case .trustModeMismatch: 2
  case .noRelay: 3
  case .signersNotAuthorized: 4
  case .bodyTooLarge: 5
  case .tooManyIdentities: 6
  case .invalidName: 7
  case .duplicateName: 8
  case .identitiesNotSorted: 9
  case .malformedKey: 10
  case .invalidRelayUse: 11
  case .rosterNotCurrent: 12
  case .rosterMismatch: 13
  case .admissionMismatch: 14
  case .admissionConflict: 15
  case .staleAdmission: 16
  }
}

@Test(.timeLimit(.minutes(1))) func everyRelayAdmissionRejectionIsListed() {
  #expect(Set(everyRelayAdmissionRejection.map(ordinal)) == Set(0...16))
  #expect(Set(everyRelayAdmissionRejection.map(\.reason)).count == everyRelayAdmissionRejection.count)
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeRelayAdmissionVectors() throws {
  try write(
    try RelayAdmissionVectorFile.kept(
      try? RelayAdmissionVectorFile.load(), generated: try RelayAdmissionVectorGenerator().file()),
    to: RelayAdmissionVectorFile.url)
}

/// The writer keeps the objects of each group whose cases still verify against them, so appending a group, or
/// changing what a kept group's cases expect, re-signs nothing else.
@Test(.timeLimit(.minutes(1))) func theRelayAdmissionVectorWriterKeepsWhatStillVerifies() throws {
  let file = try RelayAdmissionVectorFile.load()
  let generated = try RelayAdmissionVectorGenerator().file()
  #expect(try encodedVector(RelayAdmissionVectorFile.kept(file, generated: generated)) == encodedVector(file))
  var withoutLast = file
  let last = try #require(file.groups.last)
  withoutLast.groups.removeLast()
  let refilled = try RelayAdmissionVectorFile.kept(withoutLast, generated: generated)
  for name in file.firstGroupObjects() { #expect(refilled.objects[name] == file.objects[name]) }
  let added = try #require(refilled.groups.last)
  #expect(added.name == last.name)
  #expect(added.genesisAnchor.vaultNodeKey != last.genesisAnchor.vaultNodeKey)
  #expect(try refilled.mismatches() == [])
}

// MARK: - File format

struct RelayAdmissionVectorFile: VectorDocument {
  static let url = vectorURL("relay-admission.json")

  var description: String
  var verifier: RelayAdmissionVectorVerifier
  var objects: [String: String]
  var cases: [VectorCase]
  var projections: [ProjectionVector]
  /// Groups appended later, each with a production chain of its own; no two share an object.
  var groups: [RelayAdmissionVectorGroup]

  static func load() throws -> RelayAdmissionVectorFile { try load(from: url) }

  func withoutKeys() -> RelayAdmissionVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    copy.verifier.developmentKey = ""
    for index in copy.projections.indices { copy.projections[index].body = "" }
    for index in copy.groups.indices {
      copy.groups[index].genesisAnchor.vaultNodeKey = ""
      copy.groups[index].genesisAnchor.consolePresenceKey = ""
      for projection in (copy.groups[index].projections ?? []).indices {
        copy.groups[index].projections?[projection].body = ""
      }
    }
    return copy
  }

  /// `generated`, keeping from `existing` the keys and objects of the first group and of each later group, by name,
  /// whose generated cases and projections still verify against them. Signing is randomized, so re-signing would
  /// change every object without changing what the vectors test.
  static func kept(_ existing: Self?, generated: Self) throws -> Self {
    guard let existing else { return generated }
    var file = generated
    var first = generated
    first.groups = []
    first.verifier = existing.verifier
    let names = generated.firstGroupObjects()
    if try encodedVector(existing.withoutKeys().verifier) == encodedVector(generated.withoutKeys().verifier),
      names.allSatisfy({ existing.objects[$0] != nil })
    {
      first.objects = existing.objects.filter { names.contains($0.key) }
      first = try first.filled()
      if (try? first.firstGroupMismatches()) == [] {
        file.verifier = first.verifier
        file.cases = first.cases
        file.projections = first.projections
        file.objects.merge(first.objects) { $1 }
      }
    }
    for (index, group) in generated.groups.enumerated() {
      guard let held = existing.groups.first(where: { $0.name == group.name }) else { continue }
      let names = group.objects()
      guard names.allSatisfy({ existing.objects[$0] != nil }) else { continue }
      var candidate = group
      candidate.genesisAnchor = held.genesisAnchor
      var alone = file
      alone.objects = existing.objects.filter { names.contains($0.key) }
      alone.cases = []
      alone.projections = []
      alone.groups = [candidate]
      alone = try alone.filled()
      if (try? alone.mismatches(of: alone.groups[0])) == [] {
        file.groups[index] = alone.groups[0]
        file.objects.merge(alone.objects) { $1 }
      }
    }
    return file
  }

  /// The names of the first group's objects: its rosters and its cases' steps.
  func firstGroupObjects() -> Set<String> {
    Set(verifier.rosters + verifier.developmentRosters + cases.flatMap { $0.steps.map(\.object) })
  }

  /// The content hashes and projections computed again from the objects held.
  private func filled() throws -> Self {
    var copy = self
    func rehash(_ cases: inout [VectorCase]) throws {
      for caseIndex in cases.indices {
        for stepIndex in cases[caseIndex].steps.indices
        where cases[caseIndex].steps[stepIndex].expect == "accepted" {
          cases[caseIndex].steps[stepIndex].contentHash =
            try SignedObject(parsing: object(cases[caseIndex].steps[stepIndex].object)).contentHash.hex
        }
      }
    }
    func refill(_ projections: inout [ProjectionVector]) throws {
      for index in projections.indices {
        let projection = projections[index]
        let document = try JSONDecoder().decode(
          RosterDocument.self, from: SignedObject(parsing: object(projection.roster)).body)
        projections[index] = try ProjectionVector(
          name: projection.name, roster: projection.roster, at: projection.at, of: document)
      }
    }
    try rehash(&copy.cases)
    try refill(&copy.projections)
    for index in copy.groups.indices {
      try rehash(&copy.groups[index].cases)
      if var projections = copy.groups[index].projections {
        try refill(&projections)
        copy.groups[index].projections = projections
      }
    }
    return copy
  }

  func mismatches() throws -> [String] {
    var found = try firstGroupMismatches()
    for group in groups { found += try mismatches(of: group) }
    return found
  }

  /// The first group's cases and projections: the production chain against the verifier block's anchor and the
  /// development chain under its development key.
  func firstGroupMismatches() throws -> [String] {
    let clock = ManualClock(verifier.now)
    var rosters = try chain(
      verifier.rosters, trust: .production(genesisAnchor: anchor(verifier.genesisAnchor)), clock)
    rosters.merge(
      try chain(
        verifier.developmentRosters, trust: .insecureDevelopment(developmentKey: developmentKey()), clock)
    ) { $1 }
    var found: [String] = []
    for vectorCase in cases {
      let development = vectorCase.trust == "development"
      found += try mismatches(
        of: vectorCase,
        against: vectorCase.roster ?? (development ? verifier.developmentRosters : verifier.rosters).last,
        trust: development
          ? .insecureDevelopment(developmentKey: developmentKey()) : .production(genesisAnchor: nil),
        rosters: rosters, clock: clock)
    }
    return try found + Self.mismatches(of: projections, rosters: rosters)
  }

  /// Each projection against the roster it names, among `rosters`.
  private static func mismatches(
    of projections: [ProjectionVector], rosters: [String: VerifiedRoster]
  ) throws -> [String] {
    var found: [String] = []
    for vector in projections {
      guard let roster = rosters[vector.roster] else { throw VectorError(description: "no \(vector.roster)") }
      let projection = RelayAdmission.projection(of: roster.document, at: vector.at)
      guard let body = Data(base64Encoded: vector.body) else {
        throw VectorError(description: "body is not base64")
      }
      if try projection != JSONDecoder().decode(RelayAdmission.Body.self, from: body)
        || projection.identities.map(\.id) != vector.ids
      {
        found.append("projection \(vector.name)")
      }
    }
    return found
  }

  /// A later group's cases, under production trust, against its own chain.
  func mismatches(of group: RelayAdmissionVectorGroup) throws -> [String] {
    let clock = ManualClock(verifier.now)
    let rosters = try chain(
      group.rosters, trust: .production(genesisAnchor: anchor(group.genesisAnchor)), clock)
    var found: [String] = []
    for vectorCase in group.cases {
      found += try mismatches(
        of: vectorCase, against: vectorCase.roster ?? group.rosters.last,
        trust: .production(genesisAnchor: nil),
        rosters: rosters, clock: clock)
    }
    return try found + Self.mismatches(of: group.projections ?? [], rosters: rosters)
  }

  /// Each roster of `names` by name: the chain accepted in order up to it.
  private func chain(
    _ names: [String], trust: RosterTrust, _ clock: ManualClock
  ) throws -> [String: VerifiedRoster] {
    let rosterVerifier = RosterVerifier(
      fleetID: verifier.fleetID, audiences: [RosterVerifier.audience], trust: trust,
      consoleOnlyPermissions: Set(verifier.consoleOnlyPermissions), clock: clock,
      replayStore: InMemoryReplayStore(),
      engineVersion: try #require(SemanticVersion(unnamedVectorEngineVersion)))
    var rosters: [String: VerifiedRoster] = [:]
    var current: VerifiedRoster?
    for name in names {
      let roster = try rosterVerifier.verify(
        try object(name), current: current, highestEpochSeen: current?.document.epoch ?? 0)
      rosters[name] = roster
      current = roster
    }
    return rosters
  }

  private func mismatches(
    of vectorCase: VectorCase, against rosterName: String?, trust: RosterTrust,
    rosters: [String: VerifiedRoster], clock: ManualClock
  ) throws -> [String] {
    guard let current = rosterName.flatMap({ rosters[$0] }) else {
      throw VectorError(description: "\(vectorCase.name): no roster")
    }
    let admissionVerifier = RelayAdmissionVerifier(
      fleetID: verifier.fleetID, trust: trust, clock: clock, replayStore: InMemoryReplayStore())
    var held: VerifiedRelayAdmission?
    var found: [String] = []
    for (index, step) in vectorCase.steps.enumerated() {
      let encoded = try object(step.object)
      let outcome = Self.run(encoded, admissionVerifier, current: current, held: &held)
      if outcome.result != step.expect || outcome.contentHash != step.contentHash
        || outcome.alert != step.alert
      {
        found.append(
          "\(vectorCase.name) step \(index): expected \(step.expect) (alert \(String(describing: step.alert))), "
            + "got \(outcome.result) (alert \(String(describing: outcome.alert)))")
      }
    }
    if let expected = vectorCase.held,
      try held?.contentHash != SignedObject(parsing: object(expected)).contentHash
    {
      found.append("\(vectorCase.name): holds \(String(describing: held?.contentHash.hex))")
    }
    return found
  }

  /// A holder's handling of one record: checked as a first copy, kept when newer; a replay checked again as a
  /// repeat; and for a refusal, whether it raises an alert.
  private static func run(
    _ encoded: Data, _ verifier: RelayAdmissionVerifier, current: VerifiedRoster,
    held: inout VerifiedRelayAdmission?
  ) -> (result: String, contentHash: String?, alert: Bool?) {
    let epoch = current.document.epoch
    let rejection: RelayAdmissionRejection
    do {
      let admission = try verifier.commit(
        try verifier.check(encoded, current: current, highestEpochSeen: epoch, held: held))
      held = admission
      return ("accepted", admission.contentHash.hex, nil)
    } catch .object(.replayed) {
      do {
        _ = try verifier.checkRepeat(encoded, current: current, highestEpochSeen: epoch, held: held)
        return ("repeat", nil, nil)
      } catch {
        rejection = error
      }
    } catch {
      rejection = error
    }
    return (rejection.reason, nil, verifier.raisesAlert(rejection, of: encoded, current: current))
  }

  private func anchor(_ anchor: VectorAnchor) throws -> GenesisAnchor {
    GenesisAnchor(
      vaultNode: anchor.vaultNode, vaultNodeKey: try publicKey(base64: anchor.vaultNodeKey),
      console: anchor.console, consolePresenceKey: try publicKey(base64: anchor.consolePresenceKey))
  }

  private func developmentKey() throws -> CompositePublicKey {
    try publicKey(base64: verifier.developmentKey)
  }
}

/// Cases appended after the first group, with a production chain and genesis anchor of their own, so they are signed
/// without touching the first group's objects.
struct RelayAdmissionVectorGroup: Codable {
  var name: String
  var description: String
  var genesisAnchor: VectorAnchor
  /// Names of roster objects, accepted in order against the group's anchor.
  var rosters: [String]
  var cases: [VectorCase]
  /// The lists records of the group's rosters carry, as the file's `projections` give them.
  var projections: [ProjectionVector]? = nil

  /// The names of the group's objects: its rosters and its cases' steps.
  func objects() -> Set<String> { Set(rosters + cases.flatMap { $0.steps.map(\.object) }) }

  enum CodingKeys: String, CodingKey {
    case name, description
    case genesisAnchor = "genesis_anchor"
    case rosters, cases, projections
  }
}

struct RelayAdmissionVectorVerifier: Codable {
  var fleetID: UUID
  var now: Int64
  var maximumLifetime: Int64
  var maximumIdentities: Int
  var maximumBodyBytes: Int
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor
  var developmentKey: String
  /// Names of production roster objects, accepted in order against the genesis anchor.
  var rosters: [String]
  /// Names of development roster objects, accepted in order under the development key.
  var developmentRosters: [String]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case now
    case maximumLifetime = "maximum_lifetime"
    case maximumIdentities = "maximum_identities"
    case maximumBodyBytes = "maximum_body_bytes"
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case developmentKey = "development_public_key"
    case rosters
    case developmentRosters = "development_rosters"
  }
}

/// The list a record issued at `at` must carry for the named roster: its ids, and the body as base64, compared as
/// decoded entries rather than bytes. The body is base64 so that no key stands in the file as a bare string, and
/// written with sorted members so that writing it again gives the same bytes.
struct ProjectionVector: Codable {
  var name: String
  var roster: String
  var at: Int64
  var ids: [String]
  var body: String

  init(name: String, roster: String, at: Int64, of document: RosterDocument) throws {
    let projection = RelayAdmission.projection(of: document, at: at)
    self.name = name
    self.roster = roster
    self.at = at
    ids = projection.identities.map(\.id)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    body = try encoder.encode(projection).base64EncodedString()
  }
}

// MARK: - Generator

/// Builds the relay admission vectors with throwaway keys; only public keys are written out.
struct RelayAdmissionVectorGenerator {
  static let relayID = "5c1e0a3f9b2d4e6f8a7c6b5d4e3f2a1b"
  static let developmentRelayID = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"
  /// The relay ids of the roster-changes group: its version 2, then version 3 on.
  static let changedRelayIDs = ("3a4b5c6d7e8f90a1b2c3d4e5f6071829", "7e6d5c4b3a2918070f1e2d3c4b5a6978")
  /// The relay id of the forgeries-and-limits group.
  static let limitsRelayID = "d4c3b2a1f0e9d8c7b6a5948372615041"
  /// The relay id of the serve group.
  static let servingRelayID = "6f5e4d3c2b1a40918273645546372819"

  let fleet: RosterFixture
  let vaultPresence: SoftwareCompositeSigningKey
  let phone: SoftwareCompositeSigningKey
  let suspendedPhone: SoftwareCompositeSigningKey
  let tablet: SoftwareCompositeSigningKey
  let stranger: SoftwareCompositeSigningKey
  /// The roster-changes group's fleet, with a second vault node and two more client devices.
  let changes: RosterFixture
  let secondVaultNode: SoftwareCompositeSigningKey
  let revokedPhone: SoftwareCompositeSigningKey
  let expiringPhone: SoftwareCompositeSigningKey
  /// The forgeries-and-limits group's fleet.
  let limits: RosterFixture
  /// The serve group's fleet, and its gateway's key.
  let serving: RosterFixture
  let gateway: SoftwareCompositeSigningKey
  let now = Fixture.now
  /// The tablet's `expires`: a record issued through this second lists it.
  var tabletExpires: Int64 { now - 30 }

  init() throws {
    fleet = try RosterFixture(keys: .fresh)
    vaultPresence = try SoftwareCompositeSigningKey()
    phone = try SoftwareCompositeSigningKey()
    suspendedPhone = try SoftwareCompositeSigningKey()
    tablet = try SoftwareCompositeSigningKey()
    stranger = try SoftwareCompositeSigningKey()
    changes = try RosterFixture(keys: .fresh)
    secondVaultNode = try SoftwareCompositeSigningKey()
    revokedPhone = try SoftwareCompositeSigningKey()
    expiringPhone = try SoftwareCompositeSigningKey()
    limits = try RosterFixture(keys: .fresh)
    serving = try RosterFixture(keys: .fresh)
    gateway = try SoftwareCompositeSigningKey()
  }

  func file() throws -> RelayAdmissionVectorFile {
    let objects = VectorObjects()
    let first = try fleet.genesis()
    let firstObject = try fleet.signedByVaultAndConsole(first, rosterVersion: 0)
    let second = try marked(after: first, previous: firstObject)
    let secondObject = try fleet.signedByVaultAndConsole(second, rosterVersion: 1)
    var developmentFirst = try fleet.genesis()
    developmentFirst.relay = RosterRelay(id: Self.developmentRelayID, origins: ["https://relay.example.net"])
    let developmentFirstObject = try fleet.signedByDevelopmentKey(developmentFirst)
    var developmentSecond = developmentFirst
    developmentSecond.version = 2
    developmentSecond.previousHash = try SignedObject(parsing: developmentFirstObject).contentHash
    developmentSecond.identities[3].relay = [.client]
    let developmentSecondObject = try fleet.signedByDevelopmentKey(developmentSecond, rosterVersion: 1)
    for (name, object) in [
      ("roster-1", firstObject), ("roster-2", secondObject), ("development-roster-1", developmentFirstObject),
      ("development-roster-2", developmentSecondObject),
    ] {
      _ = try objects.step(name, object, "accepted")
    }
    let cases =
      try cases(objects, first: first, second: second)
      + developmentCases(objects, first: developmentFirst, second: developmentSecond)
    let groups = [try rosterChanges(objects), try forgeriesAndLimits(objects), try serve(objects)]
    return RelayAdmissionVectorFile(
      description: [
        "Relay admission vectors (docs/spec/relay.md, Admission). Each roster in the verifier block is its chain",
        "accepted in order up to it at now: rosters against the genesis anchor, development_rosters under the",
        "development key. A case runs against its roster, or the last of its trust's chain when absent, under",
        "production trust or, for trust development, the development key, with that roster's epoch as the",
        "highest epoch seen, a fresh replay store and no record held, at now. Each step names a base64 entry in",
        "objects. A holder checks a step as a first copy; accepted, it is recorded against replay and held. One",
        "refused as replayed is checked again as a repeat: \"repeat\" when the replay store holds it and it has",
        "the held record's content hash, or the reason it is refused for. alert, on each refused step, is whether",
        "the refusal raises an alert. held, where present, names the object whose record is held after the",
        "steps. Each group in groups is accepted the same way, its rosters against its own genesis",
        "anchor, and its cases run under production trust against their roster or the group's last.",
        "Each projection, of the file or of a group, gives the list a record issued at `at` carries for the named",
        "roster:",
        "its ids in order, and its body as base64, to compare as decoded entries, not bytes. Keys are throwaway;",
        "only public keys are included.",
      ].joined(separator: " "),
      verifier: RelayAdmissionVectorVerifier(
        fleetID: Fixture.fleet, now: now, maximumLifetime: RelayAdmission.maximumLifetime,
        maximumIdentities: RelayAdmission.maximumIdentities, maximumBodyBytes: RelayAdmission.maximumBodySize,
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
        developmentKey: fleet.developmentKey.publicKey.rawRepresentation.base64EncodedString(),
        rosters: ["roster-1", "roster-2"],
        developmentRosters: ["development-roster-1", "development-roster-2"]),
      objects: objects.byName, cases: cases,
      projections: [
        try ProjectionVector(name: "now", roster: "roster-2", at: now, of: second),
        try ProjectionVector(name: "expiry-inclusive", roster: "roster-2", at: tabletExpires, of: second),
        try ProjectionVector(name: "expired", roster: "roster-2", at: tabletExpires + 1, of: second),
        try ProjectionVector(name: "no-relay", roster: "roster-1", at: now, of: first),
        try ProjectionVector(name: "no-marks", roster: "development-roster-1", at: now, of: developmentFirst),
      ], groups: groups)
  }

  /// A chain of its own whose version 2 adds a relay record, the built-in gateway role and a gateway: the laptop marked
  /// client, the worker route, push and serve, and the gateway serve alone. A record lists neither `serve` nor the
  /// gateway, and one that lists either is refused.
  private func serve(_ objects: VectorObjects) throws -> RelayAdmissionVectorGroup {
    let first = try serving.genesis()
    let firstObject = try serving.signedByVaultAndConsole(first, rosterVersion: 0)
    var second = first
    second.version = 2
    second.previousHash = try SignedObject(parsing: firstObject).contentHash
    second.relay = RosterRelay(id: Self.servingRelayID, origins: ["https://relay.example.com"])
    second.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
          Grant(permission: $0, scope: GrantScope(), condition: .none)
        }))
    second.identities[2].relay = [.route, .push, .serve]
    second.identities[3].relay = [.client]
    var gatewayIdentity = second.identities[2]
    gatewayIdentity.id = "gateway-1"
    gatewayIdentity.identityKey.publicKey = gateway.publicKey.rawRepresentation
    gatewayIdentity.bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
    gatewayIdentity.relay = [.serve]
    second.identities.append(gatewayIdentity)
    let secondObject = try serving.signedByVaultAndConsole(second, rosterVersion: 1)
    let names = ["serving-roster-1", "serving-roster-2"]
    for (name, object) in zip(names, [firstObject, secondObject]) {
      _ = try objects.step(name, object, "accepted")
    }
    let byVault1 = [ObjectSigner.identity(.rosterKey("vault-1"), serving.vaultNode)]
    let listed = RelayAdmission.projection(of: second, at: now).identities
    func listing(_ identities: [RelayAdmission.Entry], signers: [ObjectSigner]? = nil) throws -> Data {
      try signed(
        second, signers: signers ?? byVault1,
        identities: identities.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
      ).encoded
    }
    func single(_ name: String, _ description: String, _ object: Data, _ expect: String, alert: Bool? = nil)
      throws -> VectorCase
    {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step("serving-\(name)", object, expect, alert: alert)])
    }
    let gatewayKey = gateway.publicKey.rawRepresentation
    let serveOnly = listed + [RelayAdmission.Entry(id: "gateway-1", identityKey: gatewayKey, uses: [.serve])]
    let tampered = try listing(serveOnly)
    let cases = [
      try single(
        "projection-without-serve",
        "By vault-1: the laptop as client and worker-1 as route and push. Neither serve nor gateway-1 is listed.",
        try signed(second, signers: byVault1).encoded, "accepted"),
      try single(
        "entry-lists-serve", "The projection, with worker-1 listed as route, push and serve.",
        try listing(
          listed.map { entry in
            var entry = entry
            if entry.id == "worker-1" { entry.uses = [.route, .push, .serve] }
            return entry
          }), "invalid_relay_use", alert: true),
      try single(
        "serve-only-entry", "The projection, with gateway-1 listed as serve.",
        try listing(serveOnly), "invalid_relay_use", alert: true),
      try single(
        "serve-only-as-route",
        "The projection, with gateway-1, which is marked serve alone, listed as route: not the projection.",
        try listing(
          listed + [RelayAdmission.Entry(id: "gateway-1", identityKey: gatewayKey, uses: [.route])]),
        "admission_mismatch", alert: true),
      try single(
        "serve-entry-other-key",
        "gateway-1 listed as serve, signed as vault-1 with a key the roster does not hold: the signature is checked "
          + "before the entries, so it raises no alert.",
        try listing(serveOnly, signers: [.identity(.rosterKey("vault-1"), stranger)]), "invalid_signature",
        alert: false),
      try single(
        "serve-entry-tampered",
        "gateway-1 listed as serve by vault-1, with the signature's last byte changed.",
        flipping(tampered, at: tampered.count - 1), "invalid_signature", alert: false),
    ]
    return RelayAdmissionVectorGroup(
      name: "serve",
      description:
        "The serve relay use, which no record lists: the projection drops it, and leaves out an identity marked serve "
        + "alone.",
      genesisAnchor: VectorAnchor(
        vaultNode: "vault-1",
        vaultNodeKey: serving.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
        console: "console-1",
        consolePresenceKey: serving.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
      rosters: names, cases: cases,
      projections: [try ProjectionVector(name: "serve-left-out", roster: names[1], at: now, of: second)])
  }

  /// A chain of its own whose version 2 adds a relay record and marks the laptop. A record naming a newer roster is
  /// refused for that roster only once its signatures verify: one signed as vault-1 with another key, and a genuine
  /// one with a byte of its signature changed, stay `invalid_signature` with no alert. A list of exactly 256 entries
  /// passes every body check.
  private func forgeriesAndLimits(_ objects: VectorObjects) throws -> RelayAdmissionVectorGroup {
    let first = try limits.genesis()
    let firstObject = try limits.signedByVaultAndConsole(first, rosterVersion: 0)
    var second = first
    second.version = 2
    second.previousHash = try SignedObject(parsing: firstObject).contentHash
    second.relay = RosterRelay(id: Self.limitsRelayID, origins: ["https://relay.example.com"])
    second.identities[3].relay = [.client]
    let secondObject = try limits.signedByVaultAndConsole(second, rosterVersion: 1)
    let names = ["limits-roster-1", "limits-roster-2"]
    for (name, object) in zip(names, [firstObject, secondObject]) {
      _ = try objects.step(name, object, "accepted")
    }
    func single(
      _ name: String, _ description: String, _ object: Data, _ expect: String, alert: Bool
    ) throws -> VectorCase {
      VectorCase(
        name: name, description: description,
        steps: [try objects.step("limits-\(name)", object, expect, alert: alert)])
    }
    let newer = try signed(
      second, signers: [.identity(.rosterKey("vault-1"), limits.vaultNode)], rosterVersion: 3)
    let key = limits.operatorKey.publicKey.rawRepresentation
    let full = (0..<RelayAdmission.maximumIdentities).map {
      RelayAdmission.Entry(id: String(format: "id-%03d", $0), identityKey: key, uses: [.client])
    }
    let cases = [
      try single(
        "newer-roster-other-key",
        "Names roster version 3, signed as vault-1 with a key the roster does not hold.",
        try signed(second, signers: [.identity(.rosterKey("vault-1"), stranger)], rosterVersion: 3).encoded,
        "invalid_signature", alert: false),
      try single(
        "newer-roster-tampered",
        "A record by vault-1 naming roster version 3, with its signature's last byte changed.",
        flipping(newer.encoded, at: newer.encoded.count - 1), "invalid_signature", alert: false),
      try single(
        "full-list",
        "Exactly 256 entries, each with the laptop's key, by vault-1: every body check passes, and it is not the "
          + "projection.",
        try signed(
          second, signers: [.identity(.rosterKey("vault-1"), limits.vaultNode)], identities: full
        ).encoded, "admission_mismatch", alert: true),
    ]
    return RelayAdmissionVectorGroup(
      name: "forgeries-and-limits",
      description:
        "Forged and tampered records naming a newer roster, refused for their signatures, and a list at the "
        + "entry limit.",
      genesisAnchor: VectorAnchor(
        vaultNode: "vault-1",
        vaultNodeKey: limits.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
        console: "console-1",
        consolePresenceKey: limits.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
      rosters: names, cases: cases)
  }

  /// A chain of its own: version 2 adds a second vault node, the relay record and marks, one on a revoked phone and
  /// one on a phone expiring now; version 3 changes the relay id; version 4 suspends vault-2; version 5 reinstates
  /// it but takes it out of `vault_nodes`. Records of an earlier version are copies to a holder at a later one,
  /// whatever they fail for.
  private func rosterChanges(_ objects: VectorObjects) throws -> RelayAdmissionVectorGroup {
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func device(_ id: String, _ key: SoftwareCompositeSigningKey, status: IdentityStatus, expires: Int64?)
      -> RosterIdentity
    {
      RosterIdentity(
        id: id, kind: .clientDevice, owner: "operator",
        identityKey: RosterPublicKey(publicKey: key.publicKey.rawRepresentation, protection: hardware),
        presenceKey: nil, deviceClass: "phone", labels: [], bindings: [], status: status, expires: expires,
        relay: [.client])
    }
    var documents = [try changes.genesis()]
    var encoded = [try changes.signedByVaultAndConsole(documents[0], rosterVersion: 0)]
    func next(_ change: (inout RosterDocument) throws -> Void) throws {
      var document = documents[documents.count - 1]
      document.version += 1
      document.previousHash = try SignedObject(parsing: encoded[encoded.count - 1]).contentHash
      try change(&document)
      encoded.append(try changes.signedByVaultAndConsole(document, rosterVersion: document.version - 1))
      documents.append(document)
    }
    try next { document in
      document.identities.append(
        try RosterChainVectorGenerator.vaultNode(
          "vault-2", key: secondVaultNode, like: document.identities[0]))
      document.vaultNodes.append("vault-2")
      document.relay = RosterRelay(id: Self.changedRelayIDs.0, origins: ["https://relay.example.com"])
      document.identities[3].relay = [.client]
      document.identities += [
        device("phone-revoked", revokedPhone, status: .revoked, expires: nil),
        device("phone-expiring", expiringPhone, status: .active, expires: now),
      ]
    }
    try next { $0.relay?.id = Self.changedRelayIDs.1 }
    try next { $0.identities[4].status = .suspended }
    try next { document in
      document.identities[4].status = .active
      document.vaultNodes.removeAll { $0 == "vault-2" }
    }
    let names = (1...5).map { "changes-roster-\($0)" }
    for (name, object) in zip(names, encoded) { _ = try objects.step(name, object, "accepted") }
    let byVault1 = [ObjectSigner.identity(.rosterKey("vault-1"), changes.vaultNode)]
    let byVault2 = [ObjectSigner.identity(.rosterKey("vault-2"), secondVaultNode)]
    let byLaptop = [ObjectSigner.identity(.rosterKey("laptop"), changes.operatorKey)]
    let second = documents[1]
    let listed = RelayAdmission.projection(of: second, at: now).identities
    func entry(_ id: String, _ key: SoftwareCompositeSigningKey) -> RelayAdmission.Entry {
      RelayAdmission.Entry(id: id, identityKey: key.publicKey.rawRepresentation, uses: [.client])
    }
    func single(
      _ name: String, _ description: String, _ object: SignedObject, _ expect: String, alert: Bool? = nil,
      roster: Int
    ) throws -> VectorCase {
      var vectorCase = VectorCase(
        name: name, description: description,
        steps: [try objects.step("changes-\(name)", object.encoded, expect, alert: alert)])
      vectorCase.roster = names[roster - 1]
      return vectorCase
    }
    let entries = listed + [entry("phone-revoked", revokedPhone)]
    let withGhost = listed + [entry("ghost", stranger)]
    let nullUses = try JSONEncoder().encode(RelayAdmission.Body(identities: Array(listed.prefix(1))))
    guard
      let nullBody = String(data: nullUses, encoding: .utf8)?.replacingOccurrences(
        of: #""uses":["client"]"#, with: #""uses":null"#
      ).data(using: .utf8), nullBody != nullUses
    else { throw VectorError(description: "the first entry's uses are [client]") }
    let cases = [
      try single(
        "expires-at-issued-at",
        "By vault-1, naming version 2, issued now: lists phone-expiring, whose expires is now.",
        signed(second, signers: byVault1), "accepted", roster: 2),
      try single(
        "revoked-identity", "Lists phone-revoked, marked for the relay but revoked.",
        signed(
          second, signers: byVault1,
          identities: entries.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }),
        "admission_mismatch", alert: true, roster: 2),
      try single(
        "identity-not-in-roster", "Lists ghost, an id the roster does not hold, with a key it does not hold.",
        signed(
          second, signers: byVault1,
          identities: withGhost.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }),
        "admission_mismatch", alert: true, roster: 2),
      try single(
        "null-member", "An entry whose uses is null.", signed(second, signers: byVault1, body: nullBody),
        "malformed_body", alert: true, roster: 2),
      try single(
        "expired-by-laptop", "Expired, naming version 2, signed by the laptop rather than a vault node.",
        signed(second, signers: byLaptop, issuedAt: now - 7200), "expired", alert: true, roster: 2),
      try single(
        "older-roster-other-relay",
        "A record of version 2, for its relay id, against version 3, which changed it: a copy.",
        signed(second, signers: byVault1), "roster_not_current", alert: false, roster: 3),
      try single(
        "newer-roster-other-relay",
        "A record of version 3, for its relay id, against version 2, which has another.",
        signed(documents[2], signers: byVault1), "roster_stale", alert: true, roster: 2),
      try single(
        "copy-after-signer-suspended",
        "A record of version 3 by vault-2, against version 4, which suspended vault-2: a copy.",
        signed(documents[2], signers: byVault2), "roster_not_current", alert: false, roster: 4),
      try single(
        "suspended-signer", "A record of version 4 by vault-2, which it suspended.",
        signed(documents[3], signers: byVault2), "signer_not_active", alert: true, roster: 4),
      try single(
        "copy-after-signer-removed",
        "A record of version 3 by vault-2, against version 5, which took vault-2 out of vault_nodes: a copy.",
        signed(documents[2], signers: byVault2), "roster_not_current", alert: false, roster: 5),
      try single(
        "removed-signer", "A record of version 5 by vault-2, which is no longer one of its vault nodes.",
        signed(documents[4], signers: byVault2), "signers_not_authorized", alert: true, roster: 5),
    ]
    return RelayAdmissionVectorGroup(
      name: "roster-changes",
      description:
        "Records of one roster sent to a holder of another, and lists a roster forbids, against a chain whose "
        + "relay id and vault nodes change.",
      genesisAnchor: VectorAnchor(
        vaultNode: "vault-1",
        vaultNodeKey: changes.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
        console: "console-1",
        consolePresenceKey: changes.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
      rosters: names, cases: cases)
  }

  /// Version 2: the relay record, the vault node's presence key, and marks on the vault node, the worker, the laptop
  /// and three client devices, one suspended and one expiring 30 seconds before now. Ids in document order are not in
  /// byte order.
  private func marked(after first: RosterDocument, previous: Data) throws -> RosterDocument {
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func device(_ id: String, _ key: SoftwareCompositeSigningKey, status: IdentityStatus, expires: Int64?)
      -> RosterIdentity
    {
      RosterIdentity(
        id: id, kind: .clientDevice, owner: "operator",
        identityKey: RosterPublicKey(publicKey: key.publicKey.rawRepresentation, protection: hardware),
        presenceKey: nil, deviceClass: "phone", labels: [], bindings: [], status: status, expires: expires,
        relay: [.client])
    }
    var second = first
    second.version = 2
    second.previousHash = try SignedObject(parsing: previous).contentHash
    second.relay = RosterRelay(id: Self.relayID, origins: ["https://relay.example.com"])
    second.identities[0].presenceKey = RosterPublicKey(
      publicKey: vaultPresence.publicKey.rawRepresentation, protection: hardware)
    second.identities[0].relay = [.push]
    second.identities[2].relay = [.route, .push]
    second.identities[3].relay = [.client]
    second.identities += [
      device("tablet", tablet, status: .active, expires: tabletExpires),
      device("phone-2", suspendedPhone, status: .suspended, expires: nil),
      device("Zed-phone", phone, status: .active, expires: nil),
    ]
    return second
  }

  private func signed(
    _ roster: RosterDocument, signers: [ObjectSigner]? = nil, issuedAt: Int64? = nil, lifetime: Int64 = 3600,
    rosterVersion: UInt64? = nil, epoch: UInt64? = nil, fleetID: UUID = Fixture.fleet,
    identities: [RelayAdmission.Entry]? = nil, body: Data? = nil, audience: String? = nil,
    type: ObjectType = .relayAdmission
  ) throws -> SignedObject {
    let signers = signers ?? [.identity(.rosterKey("vault-1"), fleet.vaultNode)]
    let issued = issuedAt ?? now
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime,
      epoch: epoch ?? roster.epoch, rosterVersion: rosterVersion ?? roster.version,
      signer: signers[0].reference, presenceSigner: signers.dropFirst().first?.reference,
      audience: audience ?? RelayAdmission.audience(relayID: roster.relay?.id ?? Self.relayID))
    let listed = identities ?? RelayAdmission.projection(of: roster, at: issued).identities
    let body = try body ?? JSONEncoder().encode(RelayAdmission.Body(identities: listed))
    return try SignedObject.sign(header: header, body: body, signers: signers)
  }

  /// `object` with its ECDSA half mirrored, and with the ECDSA half of a second signature by `key`.
  private func copies(of object: SignedObject, by key: SoftwareCompositeSigningKey) throws -> (Data, Data) {
    let slot = object.signatures[0]
    let mirrored = reframe(
      object,
      signatures: [
        SignatureSlot(
          signer: slot.signer, role: slot.role,
          signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
      ])
    let second = try key.signature(
      for: signatureInput(of: object), context: context(for: ObjectType.relayAdmission.name))
    let recombined = reframe(
      object,
      signatures: [
        SignatureSlot(
          signer: slot.signer, role: slot.role,
          signature: mldsaHalf(of: slot.signature) + ecdsaHalf(of: second))
      ])
    return (mirrored, recombined)
  }

  private func entry(
    _ id: String, _ key: SoftwareCompositeSigningKey, _ uses: [RelayUse]
  ) -> RelayAdmission.Entry {
    RelayAdmission.Entry(id: id, identityKey: key.publicKey.rawRepresentation, uses: uses)
  }

  private func cases(
    _ objects: VectorObjects, first: RosterDocument, second roster: RosterDocument
  ) throws -> [VectorCase] {
    let listed = RelayAdmission.projection(of: roster, at: now).identities
    let valid = try signed(roster)
    let earlier = try signed(roster, issuedAt: now - 60)
    let (mirrored, recombined) = try copies(of: valid, by: fleet.vaultNode)
    let sameUniqueID = try SignedObject.sign(
      header: valid.header, body: valid.body, signers: [.identity(.rosterKey("vault-1"), fleet.vaultNode)])
    let sameTime = try signed(roster, lifetime: 7200)
    let forged = try signed(roster, signers: [.identity(.rosterKey("vault-1"), stranger)], lifetime: 7200)
    let tabletEntry = entry("tablet", tablet, [.client])
    guard let laptop = listed.first(where: { $0.id == "laptop" }),
      let worker = listed.first(where: { $0.id == "worker-1" })
    else { throw VectorError(description: "the laptop and worker-1 are marked") }
    let key = laptop.identityKey.base64EncodedString()

    func step(_ name: String, _ object: Data, _ expect: String, alert: Bool? = nil) throws -> VectorStep {
      try objects.step(name, object, expect, alert: alert)
    }
    func single(
      _ name: String, _ description: String, _ object: Data, _ expect: String, alert: Bool? = nil
    ) throws -> VectorCase {
      VectorCase(name: name, description: description, steps: [try step(name, object, expect, alert: alert)])
    }
    func listing(_ identities: [RelayAdmission.Entry]) throws -> Data {
      try signed(roster, identities: identities).encoded
    }
    func body(_ text: String) throws -> Data { try signed(roster, body: Data(text.utf8)).encoded }
    func against(_ roster: String, _ vectorCase: VectorCase) -> VectorCase {
      var copy = vectorCase
      copy.roster = roster
      return copy
    }
    func held(_ vectorCase: VectorCase, _ object: String) -> VectorCase {
      var copy = vectorCase
      copy.held = object
      return copy
    }
    let encodedValid = try JSONEncoder().encode(RelayAdmission.Body(identities: listed))
    func padded(to size: Int) throws -> Data {
      try signed(roster, body: encodedValid + Data(repeating: 0x20, count: size - encodedValid.count)).encoded
    }

    return [
      try single(
        "valid",
        "By the vault node, naming roster version 2, issued now: Zed-phone, laptop, vault-1, worker-1.",
        valid.encoded, "accepted"),
      try single(
        "lifetime-86400", "Expires 86400 seconds after it was issued.",
        try signed(roster, lifetime: 86_400).encoded, "accepted"),
      try single(
        "issued-before-expiry",
        "Issued 60 seconds ago, while the tablet had not expired: it lists the tablet too.", earlier.encoded,
        "accepted"),
      held(
        VectorCase(
          name: "repeat", description: "The same record twice: the second is a repeat.",
          steps: [try step("valid", valid.encoded, "accepted"), try step("valid", valid.encoded, "repeat")]),
        "valid"),
      held(
        VectorCase(
          name: "mirrored-and-recombined",
          description:
            "The valid record, then with its ECDSA half mirrored and from a second signature: repeats, since "
            + "signature bytes are never compared.",
          steps: [
            try step("valid", valid.encoded, "accepted"), try step("mirrored", mirrored, "repeat"),
            try step("recombined", recombined, "repeat"),
          ]),
        "valid"),
      held(
        VectorCase(
          name: "newer-replaces",
          description: "A record issued 60 seconds ago, then the valid one: both kept in turn.",
          steps: [
            try step("earlier", earlier.encoded, "accepted"), try step("valid", valid.encoded, "accepted"),
          ]),
        "valid"),
      held(
        VectorCase(
          name: "older-after-newer", description: "The record issued 60 seconds ago, after the valid one.",
          steps: [
            try step("valid", valid.encoded, "accepted"),
            try step("earlier", earlier.encoded, "stale_admission", alert: false),
          ]),
        "valid"),
      held(
        VectorCase(
          name: "superseded-copy",
          description:
            "The earlier record again once the valid one replaced it: a recorded copy, still older.",
          steps: [
            try step("earlier", earlier.encoded, "accepted"), try step("valid", valid.encoded, "accepted"),
            try step("earlier", earlier.encoded, "stale_admission", alert: false),
          ]),
        "valid"),
      held(
        VectorCase(
          name: "conflict",
          description: "Another record by the vault node with the held pair: another unique id and expiry.",
          steps: [
            try step("valid", valid.encoded, "accepted"),
            try step("same-pair", sameTime.encoded, "admission_conflict", alert: true),
          ]),
        "valid"),
      held(
        VectorCase(
          name: "conflict-same-unique-id",
          description:
            "The valid record's header and body signed again, with a new salt: another content hash.",
          steps: [
            try step("valid", valid.encoded, "accepted"),
            try step("same-unique-id", sameUniqueID.encoded, "admission_conflict", alert: true),
          ]),
        "valid"),
      held(
        VectorCase(
          name: "forged-conflict",
          description:
            "A record naming the held pair under vault-1, signed by a key the roster does not hold.",
          steps: [
            try step("valid", valid.encoded, "accepted"),
            try step("forged-same-pair", forged.encoded, "invalid_signature", alert: false),
          ]),
        "valid"),
      try single(
        "older-roster", "Names roster version 1, with its own (empty) projection.",
        try signed(first, rosterVersion: 1).encoded,
        "roster_not_current", alert: false),
      try single(
        "newer-roster", "Names roster version 3, which the holder does not hold.",
        try signed(roster, rosterVersion: 3).encoded, "roster_stale", alert: true),
      try single(
        "newer-roster-unknown-signer", "Names roster version 3, by an identity the holder does not know.",
        try signed(roster, signers: [.identity(.rosterKey("vault-9"), stranger)], rosterVersion: 3).encoded,
        "roster_stale", alert: false),
      try single(
        "epoch-mismatch", "Names roster version 2 under epoch 2; the roster's epoch is 1.",
        try signed(roster, epoch: 2).encoded, "roster_mismatch", alert: true),
      try single(
        "stale-epoch", "Epoch 0, below the highest seen.", try signed(roster, epoch: 0).encoded,
        "stale_epoch",
        alert: true),
      try single(
        "missing-identity", "Leaves out the laptop.", try listing(listed.filter { $0.id != "laptop" }),
        "admission_mismatch", alert: true),
      try single(
        "unmarked-identity", "Adds the console, which has no mark.",
        try listing(
          (listed + [entry("console-1", fleet.console, [.client])]).sorted {
            $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
          }), "admission_mismatch", alert: true),
      try single(
        "suspended-identity", "Adds phone-2, which is suspended.",
        try listing(
          (listed + [entry("phone-2", suspendedPhone, [.client])]).sorted {
            $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
          }), "admission_mismatch", alert: true),
      try single(
        "expired-identity", "Issued now, and lists the tablet, expired 30 seconds ago.",
        try listing(
          (listed + [tabletEntry]).sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }),
        "admission_mismatch", alert: true),
      try single(
        "unexpired-identity-left-out", "Issued 60 seconds ago, while the tablet had not expired, without it.",
        try signed(roster, issuedAt: now - 60, identities: listed).encoded, "admission_mismatch", alert: true),
      try single(
        "other-uses", "Lists worker-1 for route alone; its mark is route and push.",
        try listing(listed.map { $0.id == "worker-1" ? entry("worker-1", fleet.worker, [.route]) : $0 }),
        "admission_mismatch", alert: true),
      try single(
        "other-key", "Lists the laptop with Zed-phone's key.",
        try listing(listed.map { $0.id == "laptop" ? entry("laptop", phone, [.client]) : $0 }),
        "admission_mismatch", alert: true),
      try single(
        "empty-list", "No identities, while the roster marks four active ones.", try listing([]),
        "admission_mismatch", alert: true),
      try single(
        "body-1-mib", "The valid list padded with spaces to exactly 1048576 bytes.",
        try padded(to: RelayAdmission.maximumBodySize), "accepted"),
      try single(
        "body-too-large", "The valid list padded with spaces to 1048577 bytes.",
        try padded(to: RelayAdmission.maximumBodySize + 1), "body_too_large", alert: true),
      try single(
        "missing-member", "An empty object.", try body("{}"), "malformed_body", alert: true),
      try single(
        "unknown-use", "A use that is none of client, route and push.",
        try body(#"{"identities":[{"id":"laptop","identity_key":"\#(key)","uses":["relay"]}]}"#),
        "malformed_body", alert: true),
      try single(
        "key-record", "identity_key as the roster's key record, with its protection, not the bare key.",
        try body(
          #"{"identities":[{"id":"laptop","identity_key":{"public_key":"\#(key)","protection":"#
            + #"{"ecdsa":"hardware","mldsa":"hardware"}},"uses":["client"]}]}"#),
        "malformed_body", alert: true),
      try single(
        "duplicate-member-name", "identities twice.", try body(#"{"identities":[],"identities":[]}"#),
        "duplicate_member_name", alert: true),
      try single(
        "non-ascii-member-name", "A member name, after escapes, outside ASCII.",
        try body(#"{"identities":[],"\u00e9":[]}"#), "non_ascii_member_name", alert: true),
      try single(
        "non-integer-number", "A number written as 1.0.", try body(#"{"identities":[],"n":1.0}"#),
        "non_integer_number", alert: true),
      try single(
        "unknown-field", "A top-level member this engine does not know.",
        try body(#"{"identities":[],"note":"x"}"#), "unknown_field", alert: true),
      try single(
        "unknown-entry-field", "An entry with the laptop's status as well.",
        try body(
          #"{"identities":[{"id":"laptop","identity_key":"\#(key)","status":"active","uses":["client"]}]}"#),
        "unknown_field", alert: true),
      try single(
        "too-many-identities", "257 entries, each with a one-byte key.",
        try listing(
          (0...RelayAdmission.maximumIdentities).map {
            RelayAdmission.Entry(id: String(format: "id-%03d", $0), identityKey: Data([0]), uses: [.client])
          }), "too_many_identities", alert: true),
      try single(
        "invalid-name", "An id with a space.",
        try listing([RelayAdmission.Entry(id: "lap top", identityKey: laptop.identityKey, uses: [.client])]),
        "invalid_name", alert: true),
      try single(
        "duplicate-name", "The laptop twice.", try listing([laptop, laptop]), "duplicate_name", alert: true),
      try single(
        "not-sorted", "laptop before Zed-phone: Z (0x5A) sorts before l (0x6C).",
        try listing(listed.filter { $0.id == "laptop" } + listed.filter { $0.id != "laptop" }),
        "identities_not_sorted", alert: true),
      try single(
        "malformed-key", "The laptop's key without its last byte.",
        try listing([
          RelayAdmission.Entry(id: "laptop", identityKey: laptop.identityKey.dropLast(), uses: [.client])
        ]),
        "malformed_key", alert: true),
      try single(
        "empty-uses", "The laptop with no uses.",
        try listing([RelayAdmission.Entry(id: "laptop", identityKey: laptop.identityKey, uses: [])]),
        "invalid_relay_use", alert: true),
      try single(
        "uses-out-of-order", "worker-1 for push, then route.",
        try listing([
          RelayAdmission.Entry(id: "worker-1", identityKey: worker.identityKey, uses: [.push, .route])
        ]),
        "invalid_relay_use", alert: true),
      try single(
        "uses-repeated", "The laptop for client twice.",
        try listing([
          RelayAdmission.Entry(id: "laptop", identityKey: laptop.identityKey, uses: [.client, .client])
        ]),
        "invalid_relay_use", alert: true),
      try single(
        "worker-signer", "By worker-1, a node the roster does not name in vault_nodes.",
        try signed(roster, signers: [.identity(.rosterKey("worker-1"), fleet.worker)]).encoded,
        "signers_not_authorized", alert: true),
      try single(
        "console-signer", "By the console's identity key.",
        try signed(roster, signers: [.identity(.rosterKey("console-1"), fleet.console)]).encoded,
        "signers_not_authorized", alert: true),
      try single(
        "presence-added", "By the vault node, with its own presence signature as well.",
        try signed(
          roster,
          signers: [
            .identity(.rosterKey("vault-1"), fleet.vaultNode),
            .presence(.rosterKey("vault-1"), vaultPresence),
          ]
        ).encoded, "signers_not_authorized", alert: true),
      try single(
        "console-presence-added", "By the vault node, with the console's presence signature.",
        try signed(
          roster,
          signers: [
            .identity(.rosterKey("vault-1"), fleet.vaultNode),
            .presence(.rosterKey("console-1"), fleet.consolePresence),
          ]
        ).encoded, "presence_signer_mismatch", alert: false),
      try single(
        "development-key", "By the development key, which a production holder never resolves.",
        try signed(roster, signers: [.identity(.developmentKey, fleet.developmentKey)]).encoded,
        "development_signer_not_accepted", alert: false),
      try single(
        "unknown-signer", "By an identity the roster does not list.",
        try signed(roster, signers: [.identity(.rosterKey("vault-9"), stranger)]).encoded, "unknown_signer",
        alert: false),
      try single(
        "audience-fleet", "Audience fleet, a checkpoint's.", try signed(roster, audience: "fleet").encoded,
        "wrong_audience", alert: true),
      try single(
        "audience-other-relay", "Audience relay:<the development relay's id>.",
        try signed(roster, audience: RelayAdmission.audience(relayID: Self.developmentRelayID)).encoded,
        "wrong_audience", alert: true),
      try single(
        "wrong-type", "A roster-checkpoint object type with an admission body.",
        try signed(roster, type: .rosterCheckpoint).encoded, "unexpected_object_type", alert: false),
      try single(
        "wrong-fleet", "Another fleet's id.", try signed(roster, fleetID: Fixture.otherFleet).encoded,
        "wrong_fleet", alert: true),
      try single(
        "lifetime-86401", "Expires 86401 seconds after it was issued.",
        try signed(roster, lifetime: 86_401).encoded, "lifetime_too_long", alert: true),
      try single(
        "expired", "Issued 86600 seconds ago with an 86400-second lifetime.",
        try signed(roster, issuedAt: now - 86_600, lifetime: 86_400).encoded, "expired", alert: false),
      try single(
        "not-yet-valid", "Issued 121 seconds from now.", try signed(roster, issuedAt: now + 121).encoded,
        "not_yet_valid", alert: true),
      against(
        "roster-1",
        try single(
          "no-relay", "Against roster version 1, which has no relay record.", try signed(first).encoded,
          "no_relay", alert: false)),
    ]
  }

  private func developmentCases(
    _ objects: VectorObjects, first: RosterDocument, second: RosterDocument
  ) throws -> [VectorCase] {
    let development = [ObjectSigner.identity(.developmentKey, fleet.developmentKey)]
    let valid = try signed(second, signers: development)
    let (mirrored, _) = try copies(of: valid, by: fleet.developmentKey)
    func developmentCase(
      _ name: String, _ description: String, _ steps: [VectorStep], roster: String? = nil,
      trust: String? = "development"
    ) -> VectorCase {
      var vectorCase = VectorCase(name: name, description: description, steps: steps)
      vectorCase.trust = trust
      vectorCase.roster = roster
      return vectorCase
    }
    var repeated = developmentCase(
      "development-mirrored", "The development record, then with its ECDSA half mirrored: a repeat.",
      [
        try objects.step("development-valid", valid.encoded, "accepted"),
        try objects.step("development-mirrored", mirrored, "repeat"),
      ])
    repeated.held = "development-valid"
    return [
      developmentCase(
        "development-valid", "By the development key, naming development roster version 2: the laptop.",
        [try objects.step("development-valid", valid.encoded, "accepted")]),
      developmentCase(
        "development-empty", "An empty list, against development roster version 1, which marks no one.",
        [try objects.step("development-empty", try signed(first, signers: development).encoded, "accepted")],
        roster: "development-roster-1"),
      repeated,
      developmentCase(
        "development-vault-signer", "By the vault node under development trust.",
        [
          try objects.step(
            "development-vault-signer", try signed(second).encoded, "signers_not_authorized", alert: true)
        ]),
      developmentCase(
        "development-older-roster", "Names development roster version 1 while version 2 is current.",
        [
          try objects.step(
            "development-older-roster",
            try signed(
              first, signers: development, rosterVersion: 1,
              audience: RelayAdmission.audience(relayID: Self.developmentRelayID)
            ).encoded, "roster_not_current", alert: false)
        ]),
      developmentCase(
        "development-trust-against-production-roster",
        "The development record under development trust, against production roster version 2.",
        [try objects.step("development-valid", valid.encoded, "trust_mode_mismatch", alert: false)],
        roster: "roster-2"),
      developmentCase(
        "production-trust-against-development-roster",
        "The development record under production trust, against development roster version 2.",
        [try objects.step("development-valid", valid.encoded, "trust_mode_mismatch", alert: false)],
        roster: "development-roster-2", trust: nil),
    ]
  }
}
