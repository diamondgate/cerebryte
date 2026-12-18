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

  /// A directory answer carrying a prekey of `node` signed with the node's key, and the private prekey that opens
  /// what is sealed to it.
  func directoryReply(
    node: String = Fleet.mac, signingKey: SoftwareCompositeSigningKey? = nil, rosterVersion: UInt64 = 2
  ) throws -> (reply: Data, key: PrekeyPrivateKey, prekeyID: UUID) {
    let key = try Fleet.prekeyKey(for: node)
    let fleetID = try FleetTrustFile.load(from: worker.path).fleetID
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .prekey, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: Fleet.start,
      expiresAt: Fleet.start + PrekeyVerifier.maximumLifetime, epoch: 1, rosterVersion: rosterVersion,
      signer: .rosterKey(node), audience: RosterVerifier.audience)
    let prekey = try SignedObject.sign(
      header: header, body: try JSONEncoder().encode(PrekeyBody(publicKey: key.publicKeyRepresentation)),
      signers: [.identity(.rosterKey(node), signingKey ?? nodeKey)]
    ).encoded
    let reply = try JSONSerialization.data(withJSONObject: [
      "rosters": [String](), "roster_version": rosterVersion, "prekeys": [prekey.base64EncodedString()],
    ])
    return (reply, key, header.uniqueID)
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

/// A job signed by the development submitter, its payload sealed to the node from a directory answer, is admitted
/// by the new node under the new roster, and the submitter's cancel of it verifies; jobs of any other class are
/// outside its grant.
@Test(.timeLimit(.minutes(1))) func theDevelopmentSubmittersJobsAndCancelsVerifyAtTheWorker() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  _ = try fleet.sign(version: 2)
  let roster = try fleet.verifiedChain(through: 2)
  let directory = try fleet.directoryReply()
  let job = try DevelopmentFleet.signJob(
    fleetDirectory: fleet.fleetDirectory,
    job: DevelopmentFleet.DiagnosticJob(
      runSeconds: 7, exitCode: 3, maxRuntimeSeconds: 30, memoryBytes: gib, retrySafety: .sideEffects),
    directory: directory.reply, at: Fleet.start)
  #expect(job.recipients == [Fleet.mac])
  #expect(job.leftOut.isEmpty && job.refused.isEmpty)
  let verifier = WorkerVerifier(
    roster: roster, highestEpochSeen: 1, node: Fleet.mac, clock: fleet.clock,
    replayStore: InMemoryReplayStore())
  let admitted = try verifier.admit(
    jobID: job.jobID, attempt: 1, spec: job.signed, history: .none,
    privateKey: { $0 == directory.prekeyID ? directory.key : nil })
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
      try DevelopmentFleet.signJob(
        fleetDirectory: fleet.fleetDirectory, job: job, directory: try fleet.directoryReply().reply,
        at: Fleet.start)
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
    try DevelopmentFleet.signJob(
      fleetDirectory: fleet.fleetDirectory, job: job, directory: try fleet.directoryReply().reply,
      at: Fleet.start)
  }
  #expect(throws: DevelopmentFleetError.submitterNotListed(rosterVersion: 1)) {
    try DevelopmentFleet.signCancel(fleetDirectory: fleet.fleetDirectory, jobID: jobID, at: Fleet.start)
  }
  _ = try fleet.sign(version: 2)
  _ = try DevelopmentFleet.signJob(
    fleetDirectory: fleet.fleetDirectory, job: job, directory: try fleet.directoryReply().reply,
    at: Fleet.start)
  // A key file the roster does not list for the submitter.
  let keyPath = fleet.file(DevelopmentFleet.submitterKeyFileName)
  #expect(unlink(keyPath) == 0)
  _ = try DevelopmentFleet.submitterKeyFile.create(at: keyPath)
  #expect(throws: DevelopmentFleetError.submitterKeyNotListed(rosterVersion: 2)) {
    try DevelopmentFleet.signJob(
      fleetDirectory: fleet.fleetDirectory, job: job, directory: try fleet.directoryReply().reply,
      at: Fleet.start)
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

/// A job is sealed only to prekeys that pass their checks against the fleet's own signed rosters: with none left,
/// nothing is signed, and nothing ever goes in cleartext. Prekeys left out are reported.
@Test(.timeLimit(.minutes(1))) func aJobIsSealedOnlyToPrekeysTheRostersVouchFor() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  _ = try fleet.sign(version: 2)
  let job = DevelopmentFleet.DiagnosticJob(runSeconds: 5, exitCode: 0)
  // Signed by a key the roster does not list for the node, as a hostile coordinator might serve.
  let forged = try fleet.directoryReply(signingKey: try SoftwareCompositeSigningKey())
  #expect(throws: DevelopmentFleetError.notSealed(.noRecipients)) {
    try DevelopmentFleet.signJob(
      fleetDirectory: fleet.fleetDirectory, job: job, directory: forged.reply, at: Fleet.start)
  }
  let empty = Data(#"{"rosters": [], "roster_version": 2, "prekeys": []}"#.utf8)
  #expect(throws: DevelopmentFleetError.notSealed(.noRecipients)) {
    try DevelopmentFleet.signJob(
      fleetDirectory: fleet.fleetDirectory, job: job, directory: empty, at: Fleet.start)
  }
  #expect(throws: DevelopmentFleetError.malformedDirectoryReply) {
    try DevelopmentFleet.signJob(
      fleetDirectory: fleet.fleetDirectory, job: job, directory: Data("[]".utf8), at: Fleet.start)
  }
  #expect(try fleet.contents.filter { $0.hasPrefix("job") }.isEmpty)
  // A second node holds no prekey yet: it is left out. The forged prekey of the first is reported.
  let otherWorker = try TemporaryDirectory()
  _ = try fleet.addNode(
    Fleet.otherMac, publicKey: try SoftwareCompositeSigningKey().publicKey.rawRepresentation,
    into: otherWorker.path)
  _ = try fleet.sign(version: 3)
  let genuine = try fleet.directoryReply(rosterVersion: 3)
  let both = try JSONSerialization.data(withJSONObject: [
    "rosters": [String](), "roster_version": 3,
    "prekeys": try [genuine.reply, forged.reply].flatMap(prekeys(in:)),
  ])
  let sealed = try DevelopmentFleet.signJob(
    fleetDirectory: fleet.fleetDirectory, job: job, directory: both, at: Fleet.start)
  #expect(sealed.recipients == [Fleet.mac])
  #expect(sealed.leftOut == [RecipientSelection.LeftOut(node: Fleet.otherMac, reason: .noValidPrekey)])
  #expect(sealed.refused == [DirectoryPrekeys.Refused(node: Fleet.mac, reason: "invalid_signature")])
}

private func prekeys(in reply: Data) throws -> [String] {
  try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])["prekeys"] as? [String] ?? []
}

/// A directory request is signed by the submitter for the coordinator, valid 60 s, with an empty body.
@Test(.timeLimit(.minutes(1))) func aDirectoryRequestIsSignedByTheSubmitter() throws {
  let fleet = try WorkerFleet()
  _ = try fleet.addNode()
  _ = try fleet.sign(version: 2)
  let request = try SignedObject(
    parsing: try DevelopmentFleet.signDirectoryRequest(fleetDirectory: fleet.fleetDirectory, at: Fleet.start))
  #expect(request.header.objectType == .directoryRequest)
  #expect(request.header.signer == .rosterKey(DevelopmentFleet.submitterID))
  #expect(request.header.audience == "coordinator")
  #expect(request.header.expiresAt - request.header.issuedAt == 60)
  #expect(request.header.rosterVersion == 2)
  #expect(request.body == Data("{}".utf8))
}

/// `--send` reaches a coordinator on this machine only.
/// Only a loopback address literal, as the worker takes: a name such as `localhost` could resolve anywhere.
@Test(.timeLimit(.minutes(1))) func onlyALoopbackCoordinatorIsSentTo() throws {
  for (address, url) in [
    ("http://127.0.0.1:8080", "http://127.0.0.1:8080"), ("http://[::1]:8080", "http://[::1]:8080"),
    ("http://127.0.0.1:1/", "http://127.0.0.1:1"),
  ] {
    #expect(try LoopbackCoordinator(address).url.absoluteString == url)
  }
  for address in [
    "https://127.0.0.1:8080", "http://10.0.0.2:8080", "http://example.com", "http://user@127.0.0.1:8080",
    "http://127.0.0.1:8080/api", "http://127.0.0.1:8080?x=1", "127.0.0.1:8080", "", "http://localhost:9000",
    "http://127.1:8080", "http://[::ffff:127.0.0.1]:8080",
  ] {
    #expect(throws: DevelopmentFleetError.coordinatorNotLoopback(address)) {
      try LoopbackCoordinator(address)
    }
  }
}

/// The session keeps nothing between requests and goes through no proxy, as the worker's does.
@Test(.timeLimit(.minutes(1))) func aSendKeepsNothingAndGoesThroughNoProxy() throws {
  let base = URLSessionConfiguration.ephemeral
  base.connectionProxyDictionary = [kCFNetworkProxiesHTTPEnable: 1, kCFNetworkProxiesHTTPProxy: "192.0.2.1"]
  let configuration = LoopbackCoordinator.hardened(base)
  #expect(configuration.connectionProxyDictionary?.isEmpty == true)
  #expect(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies)
  #expect(configuration.urlCache == nil && configuration.urlCredentialStorage == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

/// An answer larger than any a coordinator sends is refused rather than read without bound, from the coordinator
/// and from a file alike.
@Test(.timeLimit(.minutes(1))) func anOversizedAnswerIsRefused() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [OversizedReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  await #expect(throws: DevelopmentFleetError.answerTooLarge("http://127.0.0.1:9/directory")) {
    _ = try await coordinator.send(Data(), to: "/directory")
  }
  let directory = try TemporaryDirectory()
  let path = "\(directory.path)/directory.json"
  try Data(count: LoopbackCoordinator.answerLimit + 1).write(to: URL(fileURLWithPath: path))
  #expect(throws: DevelopmentFleetError.answerTooLarge(path)) { try DevelopmentFleet.readAnswer(at: path) }
  try Data(count: 3).write(to: URL(fileURLWithPath: path))
  #expect(try DevelopmentFleet.readAnswer(at: path) == Data(count: 3))
}

/// Answers every request with a body one byte over the limit.
private final class OversizedReply: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(count: LoopbackCoordinator.answerLimit + 1))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// An answer is read as it arrives, in pieces: one of exactly the limit is read whole, and one byte more is refused.
@Test(.timeLimit(.minutes(1))) func anAnswerIsReadInPiecesUpToTheLimit() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [ChunkedReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  let answer = try await coordinator.send(Data(), to: "/at-limit")
  #expect(answer.status == 200)
  #expect(answer.body == ChunkedReply.body(count: LoopbackCoordinator.answerLimit))
  await #expect(throws: DevelopmentFleetError.answerTooLarge("http://127.0.0.1:9/over-limit")) {
    _ = try await coordinator.send(Data(), to: "/over-limit")
  }
}

/// Answers with a body of the limit, or one byte over it for `/over-limit`, in four pieces.
private final class ChunkedReply: URLProtocol, @unchecked Sendable {
  static func body(count: Int) -> Data { Data((0..<count).map { UInt8($0 % 251) }) }

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    let body = Self.body(count: LoopbackCoordinator.answerLimit + (url.path == "/over-limit" ? 1 : 0))
    let piece = body.count / 4 + 1
    for start in stride(from: 0, to: body.count, by: piece) {
      client?.urlProtocol(self, didLoad: body.subdata(in: start..<min(start + piece, body.count)))
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// A redirect is answered as it came, never followed: it could lead off this machine.
@Test(.timeLimit(.minutes(1))) func aSendFollowsNoRedirect() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [RedirectingReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  let answer = try await coordinator.send(Data(), to: "/directory")
  #expect(answer.status == 307)
  #expect(answer.body != Data("followed".utf8))
}

/// Redirects `/directory` to `/elsewhere`, which answers `followed`.
private final class RedirectingReply: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let elsewhere = URL(string: "http://127.0.0.1:9/elsewhere"),
      let redirect = HTTPURLResponse(
        url: url, statusCode: 307, httpVersion: "HTTP/1.1",
        headerFields: ["Location": elsewhere.absoluteString]),
      let followed = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    if url.path == "/directory" {
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: elsewhere), redirectResponse: redirect)
    } else {
      client?.urlProtocol(self, didReceive: followed, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("followed".utf8))
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// `--send` takes a loopback coordinator, and a directory request sent needs somewhere to keep the answer.
@Test(.timeLimit(.minutes(1))) func sendingIsCheckedBeforeAnythingIsSigned() throws {
  let request = ["--dir", "/fleet", "--output", "/request.cbo"]
  _ = try DirectoryCommand.Request.parse(request)
  _ = try DirectoryCommand.Request.parse(request + ["--send", "--reply", "/directory.json"])
  for invalid in [
    ["--send"], ["--reply", "/directory.json"],
    ["--send", "--reply", "/directory.json", "--coordinator", "http://192.0.2.1:8080"],
  ] {
    #expect(throws: (any Error).self) { try DirectoryCommand.Request.parse(request + invalid) }
  }
  let sign = ["--dir", "/fleet", "--directory", "/directory.json", "--output", "/job.cbo"]
  _ = try JobCommand.Sign.parse(sign + ["--send", "--coordinator", "http://[::1]:8080"])
  #expect(throws: (any Error).self) {
    try JobCommand.Sign.parse(sign + ["--send", "--coordinator", "https://127.0.0.1:8080"])
  }
  #expect(throws: (any Error).self) {
    try JobCommand.Sign.parse(["--dir", "/fleet", "--output", "/job.cbo"])
  }
}

/// Without `--coordinator`, `--send` reaches a coordinator started with its defaults.
@Test(.timeLimit(.minutes(1))) func sendingDefaultsToTheCoordinatorsOwnAddress() throws {
  let sign = try JobCommand.Sign.parse([
    "--dir", "/fleet", "--directory", "/directory.json", "--output", "/job.cbo", "--send",
  ])
  #expect(sign.sending.coordinator == "http://127.0.0.1:23732")
}
