import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import cerebryte_dev

private let gib: Int64 = 1 << 30

/// A development fleet from `fleet init`, a worker state directory, and the worker's node key.
private struct WorkerFleet {
  let root: TemporaryDirectory
  let coordinator: TemporaryDirectory
  let worker: TemporaryDirectory
  let fleetDirectory: String
  let nodeKey: SoftwareCompositeSigningKey
  let clock = ManualClock(Fleet.start)

  init() throws {
    root = try TemporaryDirectory()
    coordinator = try TemporaryDirectory()
    worker = try TemporaryDirectory()
    fleetDirectory = root.file("fleet")
    nodeKey = try SoftwareCompositeSigningKey()
    _ = try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: coordinator.path, at: Fleet.start)
  }

  func addNode(
    _ id: String = Fleet.mac, publicKey: Data? = nil, into worker: String? = nil
  ) throws -> DevelopmentFleet.AddedNode {
    try DevelopmentFleet.addNode(
      fleetDirectory: fleetDirectory, nodeID: id, publicKey: publicKey ?? nodeKey.publicKey.rawRepresentation,
      labels: ["macos"], caps: CapacityCaps(memoryBytes: 32 * gib, cpuMillis: 8_000),
      workerStateDirectory: worker ?? self.worker.path)
  }

  func read(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

  func file(_ name: String) -> String { "\(fleetDirectory)/\(name)" }

  /// Signs the document `add-node` wrote, as `roster sign` does, after the roster before it.
  func sign(version: UInt64) throws -> Data {
    let signed = try DevelopmentFleet.signRoster(
      try read(file("roster-\(version).json")), previous: try read(file("roster-\(version - 1).cbo")),
      key: try DevelopmentFleet.loadKey(fleetDirectory: fleetDirectory), at: Fleet.start)
    try DevelopmentFleet.writeNew(signed, to: file("roster-\(version).cbo"))
    return signed
  }

  /// The signed rosters from version 1, verified as the worker verifies them, under its own trust file.
  func verifiedChain(through version: UInt64) throws -> VerifiedRoster {
    let verifier = try FleetTrustFile.load(from: worker.path).rosterVerifier(
      clock: clock, replayStore: InMemoryReplayStore())
    var current: VerifiedRoster?
    for number in 1...version {
      current = try verifier.verify(
        try read(file("roster-\(number).cbo")), current: current, highestEpochSeen: 1)
    }
    return try #require(current)
  }

  var contents: [String] {
    get throws { try FileManager.default.contentsOfDirectory(atPath: fleetDirectory).sorted() }
  }
}

/// `add-node` writes the next roster document, adding the node with the built-in worker role and a development
/// submitter, and the fleet's trust file into the worker's state directory; signed, the roster verifies there.
@Test(.timeLimit(.minutes(1))) func addingANodeWritesTheNextRosterAndTheWorkersTrust() throws {
  let fleet = try WorkerFleet()
  let added = try fleet.addNode()
  #expect(added.document == fleet.file("roster-2.json"))
  #expect(added.submitterKey == fleet.file(DevelopmentFleet.submitterKeyFileName))
  #expect(added.trust == FleetTrustFile.path(in: fleet.worker.path))
  #expect(try fleet.root.mode(of: fleet.file(DevelopmentFleet.submitterKeyFileName)) == 0o600)
  // The same fleet and development key as the coordinator's.
  #expect(try fleet.read(added.trust) == fleet.read(FleetTrustFile.path(in: fleet.coordinator.path)))
  _ = try fleet.sign(version: 2)
  let roster = try fleet.verifiedChain(through: 2)
  let document = roster.document
  let node = try #require(document.identities.first { $0.id == Fleet.mac })
  #expect(node.kind == .node)
  #expect(node.identityKey.publicKey == fleet.nodeKey.publicKey.rawRepresentation)
  #expect(node.identityKey.protection == KeyProtection(mldsa: .software, ecdsa: .software))
  #expect(node.labels == ["macos"])
  #expect(node.capacityCaps == CapacityCaps(memoryBytes: 32 * gib, cpuMillis: 8_000))
  #expect(node.bindings == [RoleBinding(role: "worker", scope: nil, expires: nil)])
  let submitter = try #require(document.identities.first { $0.id == DevelopmentFleet.submitterID })
  #expect(submitter.kind == .operatorDevice)
  #expect(
    submitter.bindings == [
      RoleBinding(
        role: "operator-submit", scope: GrantScope(jobClasses: [DiagnosticTask.jobClass]), expires: nil)
    ])
  #expect(document.roles.filter(\.builtin).map(\.name).sorted() == ["operator-submit", "worker"])
}

/// A job signed by the development submitter is admitted by the new node under the new roster, and the
/// submitter's cancel of it verifies; jobs of any other class are outside its grant.
@Test(.timeLimit(.minutes(1))) func theDevelopmentSubmittersJobsAndCancelsVerifyAtTheWorker() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  _ = try fleet.sign(version: 2)
  let roster = try fleet.verifiedChain(through: 2)
  let job = try DevelopmentFleet.signJob(
    fleetDirectory: fleet.fleetDirectory,
    job: DevelopmentFleet.DiagnosticJob(
      runSeconds: 7, exitCode: 3, maxRuntimeSeconds: 30, memoryBytes: gib, retrySafety: .sideEffects),
    at: Fleet.start)
  let verifier = WorkerVerifier(
    roster: roster, highestEpochSeen: 1, node: Fleet.mac, clock: fleet.clock,
    replayStore: InMemoryReplayStore())
  let admitted = try verifier.admit(jobID: job.jobID, attempt: 1, spec: job.signed, history: .none)
  #expect(admitted.submitter == DevelopmentFleet.submitterID)
  #expect(admitted.schedule.jobClass == DiagnosticTask.jobClass)
  #expect(admitted.schedule.retrySafety == .sideEffects)
  #expect(admitted.schedule.maxRuntimeSeconds == 30)
  #expect(admitted.payload.task == .diagnostic(DiagnosticTask(runSeconds: 7, exitCode: 3)))
  let header = try SignedObject(parsing: job.signed).header
  #expect(header.rosterVersion == 2)
  #expect(header.expiresAt - header.issuedAt == 3600)
  #expect(job.jobID == (try SignedObject(parsing: job.signed)).contentHash.lowercaseHex)

  let cancel = try DevelopmentFleet.signCancel(
    fleetDirectory: fleet.fleetDirectory, jobID: job.jobID, at: Fleet.start)
  let accepted = try verifier.checkCancel(
    cancel,
    for: CancelTarget(
      jobID: job.jobID, submitter: DevelopmentFleet.submitterID, jobClass: DiagnosticTask.jobClass))
  #expect(accepted.acceptedUnderDevelopmentKey)
  #expect(try SignedObject(parsing: cancel).header.expiresAt == Fleet.start + 300)
}

@Test(.timeLimit(.minutes(1))) func aJobOrCancelThatWouldBeRefusedIsNotSigned() throws {
  let fleet = try WorkerFleet()
  #expect(
    throws: DevelopmentFleetError.noSubmitterKey(fleet.file(DevelopmentFleet.submitterKeyFileName))
  ) {
    try DevelopmentFleet.signCancel(
      fleetDirectory: fleet.fleetDirectory, jobID: String(repeating: "a", count: 64), at: Fleet.start)
  }
  _ = try fleet.addNode()
  _ = try fleet.sign(version: 2)
  for job in [
    DevelopmentFleet.DiagnosticJob(runSeconds: 86_401, exitCode: 0),
    DevelopmentFleet.DiagnosticJob(runSeconds: 5, exitCode: 256),
    DevelopmentFleet.DiagnosticJob(runSeconds: 5, exitCode: 0, maxRuntimeSeconds: 0),
    DevelopmentFleet.DiagnosticJob(runSeconds: 5, exitCode: 0, memoryBytes: 0),
  ] {
    #expect(throws: (any Error).self) {
      try DevelopmentFleet.signJob(fleetDirectory: fleet.fleetDirectory, job: job, at: Fleet.start)
    }
  }
  for jobID in ["", String(repeating: "A", count: 64), String(repeating: "a", count: 63)] {
    #expect(throws: DevelopmentFleetError.invalidJobID(jobID)) {
      try DevelopmentFleet.signCancel(fleetDirectory: fleet.fleetDirectory, jobID: jobID, at: Fleet.start)
    }
  }
}

/// Jobs and cancels are signed only under a signed roster that lists the submitter with the key file's key, so
/// none is signed that every worker would refuse.
@Test(.timeLimit(.minutes(1))) func nothingIsSignedUnlessTheNewestRosterListsTheSubmittersKey() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  let job = DevelopmentFleet.DiagnosticJob(runSeconds: 5, exitCode: 0)
  let jobID = String(repeating: "a", count: 64)
  // The roster that adds the submitter is not signed yet.
  #expect(throws: DevelopmentFleetError.submitterNotListed(rosterVersion: 1)) {
    try DevelopmentFleet.signJob(fleetDirectory: fleet.fleetDirectory, job: job, at: Fleet.start)
  }
  #expect(throws: DevelopmentFleetError.submitterNotListed(rosterVersion: 1)) {
    try DevelopmentFleet.signCancel(fleetDirectory: fleet.fleetDirectory, jobID: jobID, at: Fleet.start)
  }
  _ = try fleet.sign(version: 2)
  _ = try DevelopmentFleet.signJob(fleetDirectory: fleet.fleetDirectory, job: job, at: Fleet.start)
  // A key file the roster does not list for the submitter.
  let keyPath = fleet.file(DevelopmentFleet.submitterKeyFileName)
  #expect(unlink(keyPath) == 0)
  _ = try DevelopmentFleet.submitterKeyFile.create(at: keyPath)
  #expect(throws: DevelopmentFleetError.submitterKeyNotListed(rosterVersion: 2)) {
    try DevelopmentFleet.signJob(fleetDirectory: fleet.fleetDirectory, job: job, at: Fleet.start)
  }
  #expect(throws: DevelopmentFleetError.submitterKeyNotListed(rosterVersion: 2)) {
    try DevelopmentFleet.signCancel(fleetDirectory: fleet.fleetDirectory, jobID: jobID, at: Fleet.start)
  }
}

/// A second node joins the roster after the signed one; the submitter and its key stay as they are.
@Test(.timeLimit(.minutes(1))) func aSecondNodeFollowsTheSignedRosterAndKeepsTheSubmitter() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  let submitterKey = try fleet.read(fleet.file(DevelopmentFleet.submitterKeyFileName))
  _ = try fleet.sign(version: 2)
  let otherWorker = try TemporaryDirectory()
  let added = try fleet.addNode(
    Fleet.otherMac, publicKey: try SoftwareCompositeSigningKey().publicKey.rawRepresentation,
    into: otherWorker.path)
  #expect(added.document == fleet.file("roster-3.json"))
  #expect(added.submitterKey == nil)
  #expect(try fleet.read(fleet.file(DevelopmentFleet.submitterKeyFileName)) == submitterKey)
  _ = try fleet.sign(version: 3)
  let roster = try fleet.verifiedChain(through: 3)
  #expect(roster.document.identities.filter { $0.id == DevelopmentFleet.submitterID }.count == 1)
  #expect(roster.document.identities.contains { $0.id == Fleet.otherMac })
  #expect(roster.document.roles.filter { $0.name == "worker" }.count == 1)
}

/// Every refusal comes before anything is written.
@Test(.timeLimit(.minutes(1))) func anAddNodeThatIsRefusedWritesNothing() throws {
  let fleet = try WorkerFleet()
  let before = try fleet.contents
  // Not a composite public key; an id the roster already lists; not a roster name.
  for (id, key) in [
    (Fleet.mac, Data("not a key".utf8)), ("vault-1", fleet.nodeKey.publicKey.rawRepresentation),
    ("mac 1", fleet.nodeKey.publicKey.rawRepresentation),
  ] {
    #expect(throws: (any Error).self) { try fleet.addNode(id, publicKey: key) }
  }
  // A worker state directory that already has a trust file.
  try Fleet().writeTrustFile(in: fleet.worker.path)
  #expect(throws: DevelopmentFleetError.exists(FleetTrustFile.path(in: fleet.worker.path))) {
    try fleet.addNode()
  }
  // A worker state directory that is not owner-only.
  let open = fleet.root.file("open")
  try FileManager.default.createDirectory(
    atPath: open, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
  #expect(throws: StorageError.insecurePermissions(path: open)) { try fleet.addNode(into: open) }
  #expect(try fleet.contents == before)
  #expect(try FileManager.default.contentsOfDirectory(atPath: open).isEmpty)
  // The next document exists already: the last one was never signed.
  let worker = try TemporaryDirectory()
  _ = try fleet.addNode(into: worker.path)
  let afterFirst = try fleet.contents
  let other = try TemporaryDirectory()
  #expect(throws: DevelopmentFleetError.exists(fleet.file("roster-2.json"))) {
    try fleet.addNode(Fleet.otherMac, into: other.path)
  }
  #expect(try fleet.contents == afterFirst)
  #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
}

/// A node key the roster already lists is refused under a new id too: one key, one identity.
@Test(.timeLimit(.minutes(1))) func anAddNodeWithAListedKeyUnderANewIDWritesNothing() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  _ = try fleet.sign(version: 2)
  let before = try fleet.contents
  let other = try TemporaryDirectory()
  #expect(throws: DevelopmentFleetError.keyListed) { try fleet.addNode(Fleet.otherMac, into: other.path) }
  #expect(try fleet.contents == before)
  #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
}

/// A step that fails after the checks takes back everything the run wrote, so it can simply be run again.
@Test(.timeLimit(.minutes(1)), .disabled(if: geteuid() == 0, "root writes into a read-only directory"))
func anAddNodeThatFailsLateLeavesNothingBehind() throws {
  let fleet = try WorkerFleet()
  let before = try fleet.contents
  let worker = fleet.root.file("worker")
  // Owner-only, so it passes the checks, but the trust file cannot be written into it.
  try FileManager.default.createDirectory(
    atPath: worker, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
  defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker) }
  #expect(throws: FleetTrustFileError.self) { try fleet.addNode(into: worker) }
  #expect(try fleet.contents == before)
  #expect(try FileManager.default.contentsOfDirectory(atPath: worker).isEmpty)
  // Run again once the directory is writable, it succeeds.
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker)
  #expect(try fleet.addNode(into: worker).document == fleet.file("roster-2.json"))
}
