import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import cerebryte_dev

private struct Made {
  let fleetDirectory: String
  let state: TemporaryDirectory
  let root: TemporaryDirectory
  let made: DevelopmentFleet.Initialized
  let clock = ManualClock(Fleet.start)

  init() throws {
    root = try TemporaryDirectory()
    state = try TemporaryDirectory()
    fleetDirectory = root.file("fleet")
    made = try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: state.path, at: Fleet.start)
  }

  func read(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

  var key: SoftwareCompositeSigningKey {
    get throws { try DevelopmentFleet.loadKey(fleetDirectory: fleetDirectory) }
  }

  func verifiers() throws -> (RosterVerifier, RosterCheckpointVerifier) {
    let trust = try FleetTrustFile.load(from: state.path)
    return (
      trust.rosterVerifier(clock: clock, replayStore: InMemoryReplayStore()),
      trust.checkpointVerifier(clock: clock, replayStore: InMemoryReplayStore())
    )
  }
}

@Test(.timeLimit(.minutes(1))) func aDevelopmentFleetVerifiesUnderItsOwnTrustFile() throws {
  let fleet = try Made()
  #expect(try fleet.root.mode(of: fleet.fleetDirectory) == 0o700)
  #expect(try fleet.root.mode(of: "\(fleet.fleetDirectory)/\(DevelopmentFleet.keyFileName)") == 0o600)
  #expect(try fleet.state.mode(of: fleet.made.trust) == 0o600)
  let (rosters, checkpoints) = try fleet.verifiers()
  let roster = try rosters.verify(try fleet.read(fleet.made.roster), current: nil, highestEpochSeen: 0)
  #expect(roster.rosterVersion == 1)
  // The built-in roles a node or an operator device is enrolled under.
  #expect(
    roster.document.roles.filter(\.builtin).map(\.name).sorted() == [
      "coordinator", "operator-submit", "worker",
    ])
  let coordinator = try #require(roster.document.roles.first { $0.name == "coordinator" })
  #expect(
    coordinator.grants
      == ["node.route", "roster.read"].map {
        Grant(permission: $0, scope: GrantScope(), condition: .none)
      })
  // The operator's role reads its own jobs, the scheduling policy and the metrics, the reads a session answers.
  let operatorSubmit = try #require(roster.document.roles.first { $0.name == "operator-submit" })
  #expect(
    operatorSubmit.grants.map(\.permission) == [
      "jobs.submit", "jobs.status.read", "jobs.cancel", "roster.read", "policy.read", "metrics.read",
    ])
  #expect(operatorSubmit.grants.first { $0.permission == "policy.read" }?.scope == GrantScope())
  #expect(operatorSubmit.grants.first { $0.permission == "metrics.read" }?.scope == GrantScope())
  // No operator device: each joins by enrollment.
  #expect(roster.document.identities.map(\.id) == ["vault-1", "console-1"])
  #expect(roster.acceptedUnderDevelopmentKey)
  #expect(roster.document.fleetID == fleet.made.fleetID)
  // The document file is the signed body, byte for byte.
  #expect(try SignedObject(parsing: fleet.read(fleet.made.roster)).body == fleet.read(fleet.made.document))
  let checkpoint = try checkpoints.verify(
    try fleet.read(fleet.made.checkpoint), current: roster, highestEpochSeen: 1)
  #expect(checkpoint.rosterHash == roster.contentHash)
  #expect(checkpoint.issuedAt == Fleet.start)
}

@Test(.timeLimit(.minutes(1))) func anEditedDocumentIsSignedAsTheSuccessor() throws {
  let fleet = try Made()
  let (rosters, checkpoints) = try fleet.verifiers()
  let first = try fleet.read(fleet.made.roster)
  let genesis = try rosters.verify(first, current: nil, highestEpochSeen: 0)
  var next = genesis.document
  next.version = 2
  next.previousHash = genesis.contentHash
  next.scheduling = SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 45))
  let signed = try DevelopmentFleet.signRoster(
    try JSONEncoder().encode(next), previous: first, key: try fleet.key, at: Fleet.start)
  let second = try rosters.verify(signed, current: genesis, highestEpochSeen: 1)
  #expect(second.document.scheduling == next.scheduling)
  let checkpoint = try DevelopmentFleet.signCheckpoint(of: signed, key: try fleet.key, at: Fleet.start + 5)
  #expect(try checkpoints.verify(checkpoint, current: second, highestEpochSeen: 1).rosterVersion == 2)
  // A document that is not strict I-JSON for a roster is not signed.
  var unknown = try #require(
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(next)) as? [String: Any])
  unknown["note"] = 1
  #expect(throws: StrictJSONBodyError.unknownField) {
    try DevelopmentFleet.signRoster(
      try JSONSerialization.data(withJSONObject: unknown), previous: first, key: try fleet.key,
      at: Fleet.start)
  }
}

/// A document edited by hand is signed only when its keys are canonical base64 (docs/spec/signed-object.md,
/// "Conventions"): every engine refuses a roster with any other spelling, so `roster sign` refuses to sign one.
@Test(.timeLimit(.minutes(1)), arguments: NonCanonicalBase64.allCases)
func aDocumentWithAKeyNotInCanonicalBase64IsNotSigned(form: NonCanonicalBase64) throws {
  let fleet = try Made()
  let (rosters, _) = try fleet.verifiers()
  let first = try fleet.read(fleet.made.roster)
  let genesis = try rosters.verify(first, current: nil, highestEpochSeen: 0)
  var next = genesis.document
  next.version = 2
  next.previousHash = genesis.contentHash
  let key = try #require(next.identities.first).identityKey.publicKey
  let encoder = JSONEncoder()
  encoder.outputFormatting = .withoutEscapingSlashes
  let text = String(decoding: try encoder.encode(next), as: UTF8.self)
  let canonical = key.base64EncodedString()
  #expect(text.contains(canonical))
  let spelling = try #require(form.spelling(of: key)).replacingOccurrences(of: "\n", with: #"\n"#)
  #expect(throws: StrictJSONBodyError.malformedBody) {
    try DevelopmentFleet.signRoster(
      Data(text.replacingOccurrences(of: canonical, with: spelling).utf8), previous: first,
      key: try fleet.key, at: Fleet.start)
  }
}

@Test(.timeLimit(.minutes(1))) func initializingTwiceReplacesNothing() throws {
  let fleet = try Made()
  let trust = try fleet.read(fleet.made.trust)
  #expect(throws: (any Error).self) {
    try DevelopmentFleet.initialize(
      fleetDirectory: fleet.fleetDirectory, coordinatorStateDirectory: fleet.state.path, at: Fleet.start)
  }
  #expect(try fleet.read(fleet.made.trust) == trust)
  #expect(throws: (any Error).self) {
    try DevelopmentFleet.writeNew(Data(), to: fleet.made.roster)
  }
}

/// Every path is checked before anything is written, so a refused init leaves nothing behind.
@Test(.timeLimit(.minutes(1))) func anInitThatWouldReplaceAnythingWritesNothing() throws {
  let root = try TemporaryDirectory()
  let state = try TemporaryDirectory()
  try Fleet().writeTrustFile(in: state.path)
  let fleetDirectory = root.file("fleet")
  #expect(throws: DevelopmentFleetError.exists(FleetTrustFile.path(in: state.path))) {
    try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: state.path, at: Fleet.start)
  }
  #expect(!FileManager.default.fileExists(atPath: fleetDirectory))
  // A fleet directory already holding a key: refused, and the key is not reused.
  let other = try TemporaryDirectory()
  _ = try DevelopmentSigningKeyFile.loadOrCreate(at: "\(fleetDirectory)-key")
  try FileManager.default.createDirectory(
    atPath: fleetDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  try FileManager.default.moveItem(
    atPath: "\(fleetDirectory)-key", toPath: "\(fleetDirectory)/\(DevelopmentFleet.keyFileName)")
  #expect(throws: DevelopmentFleetError.exists("\(fleetDirectory)/\(DevelopmentFleet.keyFileName)")) {
    try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: other.path, at: Fleet.start)
  }
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: fleetDirectory) == [DevelopmentFleet.keyFileName])
  #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
}

/// The state directory, and the fleet directory if it exists, are checked before anything is written.
@Test(.timeLimit(.minutes(1))) func anInitIntoAnUnsafeDirectoryWritesNothing() throws {
  let root = try TemporaryDirectory()
  let fleetDirectory = root.file("fleet")
  let state = root.file("state")
  #expect(throws: StorageError.io(path: state, errno: ENOENT)) {
    try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: state, at: Fleet.start)
  }
  try FileManager.default.createDirectory(
    atPath: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
  #expect(throws: StorageError.insecurePermissions(path: state)) {
    try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: state, at: Fleet.start)
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["state"])
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state)
  try FileManager.default.createDirectory(
    atPath: fleetDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
  #expect(throws: StorageError.insecurePermissions(path: fleetDirectory)) {
    try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: state, at: Fleet.start)
  }
  // Closed even to its owner: whether its files exist cannot be told, which is not the same as absent. Root
  // passes permission checks, so this cannot be shown as root.
  if geteuid() != 0 {
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fleetDirectory)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fleetDirectory) }
    #expect(
      throws: DevelopmentFleetError.unreadable(
        "\(fleetDirectory)/\(DevelopmentFleet.keyFileName)", errno: EACCES)
    ) {
      try DevelopmentFleet.initialize(
        fleetDirectory: fleetDirectory, coordinatorStateDirectory: state, at: Fleet.start)
    }
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: state).isEmpty)
}

/// A step that fails after the checks takes back everything the run wrote, so it can simply be run again.
@Test(.timeLimit(.minutes(1)), .disabled(if: geteuid() == 0, "root writes into a read-only directory"))
func anInitThatFailsLateLeavesNothingBehind() throws {
  let root = try TemporaryDirectory()
  let state = root.file("state")
  // Owner-only, so it passes the checks, but the trust file cannot be written into it.
  try FileManager.default.createDirectory(
    atPath: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
  defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state) }
  let created = root.file("created")
  let existing = root.file("existing")
  try FileManager.default.createDirectory(
    atPath: existing, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  for fleetDirectory in [created, existing] {
    #expect(throws: FleetTrustFileError.self) {
      try DevelopmentFleet.initialize(
        fleetDirectory: fleetDirectory, coordinatorStateDirectory: state, at: Fleet.start)
    }
  }
  #expect(!FileManager.default.fileExists(atPath: created))
  #expect(try FileManager.default.contentsOfDirectory(atPath: existing).isEmpty)
  #expect(try FileManager.default.contentsOfDirectory(atPath: state).isEmpty)
}
