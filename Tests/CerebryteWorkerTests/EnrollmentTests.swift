import CerebryteJobs
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteDeviceEnrollment
@testable import CerebryteEnrollment
@testable import CerebryteProtocol
@_spi(Testing) @testable import CerebryteStorage
@testable import CerebryteWorker

// A worker enrolling from a bundle: what it waits for, what it sends, what it writes and when, and how it resumes
// after a restart at any step (docs/spec/worker.md, "Enrollment").

/// A coordinator routing enrollment, in memory: the authority's key and prekey, the requests received, the responses
/// the test stores, and the rosters published, `perReply` at a time.
private final class EnrollmentCoordinator: EnrollmentTransport {
  struct State {
    var authority: (key: Data, prekey: Data)?
    var requestRefusal: CoordinatorProblem?
    var envelopes: [Data] = []
    var responses: [UUID: Data] = [:]
    var rosters: [Data] = []
    var perReply = Int.max
    var withholding = false
    /// Answers every directory request with the genesis roster alone, whatever it asks after.
    var redelivering = false
    var unreachable = false
    var directoryRequests: [Data] = []
    /// The clock the authority's answer is timed by, this far ahead of it in milliseconds, and how long the answer
    /// takes to come back, the coordinator holding none of it; no times without a clock, as an older coordinator.
    var clock: ManualClock?
    var clockAheadMilliseconds: Int64 = 0
    var answerTakes: TimeInterval = 0
    /// How long the coordinator says it held the read, in milliseconds.
    var holdsMilliseconds: Int64 = 0
  }

  let state = Mutex(State())

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    state.withLock { state in
      guard !state.unreachable else { return .unreachable }
      switch call {
      case .authority:
        guard let authority = state.authority else {
          return .refused(CoordinatorProblem(status: 404, reason: "not_found"))
        }
        return .authority(identityKey: authority.key, prekey: authority.prekey, clock: state.times())
      case .request(let envelope):
        if let refusal = state.requestRefusal { return .refused(refusal) }
        state.envelopes.append(envelope)
        return .received
      case .response(let requestID):
        if let response = state.responses[requestID] { return .response(response) }
        let held = state.envelopes.contains { (try? EnrollmentEnvelope(parsing: $0))?.requestID == requestID }
        return held ? .waiting : .refused(CoordinatorProblem(status: 404, reason: "not_found"))
      case .directory(let request):
        state.directoryRequests.append(request)
        let after = (try? SignedObject(parsing: request).header.rosterVersion) ?? 0
        let newer =
          state.withholding
          ? []
          : state.redelivering
            ? Array(state.rosters.prefix(1)) : state.rosters.filter { version(of: $0) > after }
        return .rosters(
          DeliveredRosters(
            rosters: Array(newer.prefix(state.perReply)), rosterVersion: state.rosters.last.map(version) ?? 0,
            checkpoint: nil))
      }
    }
  }
}

extension EnrollmentCoordinator.State {
  /// The times of an answer to the authority, moving the clock by how long the answer takes.
  fileprivate func times() -> CoordinatorTimes? {
    guard let clock else { return nil }
    let received = wholeMilliseconds(clock.now()) + clockAheadMilliseconds
    clock.advance(by: answerTakes)
    return CoordinatorTimes(receivedAt: received, repliedAt: received + holdsMilliseconds)
  }
}

/// A roster's version, read alone, as a coordinator serves a roster for a newer engine too.
private func version(of roster: Data) -> UInt64 {
  struct Versioned: Decodable { let version: UInt64 }
  guard let object = try? SignedObject(parsing: roster) else { return 0 }
  return (try? JSONDecoder().decode(Versioned.self, from: object.body))?.version ?? 0
}

/// A state directory with nothing in it yet, the fleet's authority, and a coordinator serving its prekey and the
/// genesis roster.
private struct Enrolling {
  let fleet: Fleet
  let scene: EnrollmentScene
  let directory: TemporaryDirectory
  let database: Database
  /// The worker's clock guard on `database`, following the fleet's clock: what it judges and signs by.
  let clockGuard: ClockGuard
  let coordinator = EnrollmentCoordinator()
  let log = CapturedLog()
  let alerts = CapturedAlerts()
  let bundle: EnrollmentBundle
  let grant: EnrollmentGrant
  /// The rosters the token is issued and approved under.
  let chain: [VerifiedRoster]

  /// With `fixedKeys`, the fleet's keys and the node's are the same in every run, so the words of the fingerprint
  /// are too. The node key is left as a step cut short by a restart leaves it, which the enrollment takes up again.
  /// With `deviceClockAhead`, the worker's clock is that many seconds from the fleet's, which the authority and the
  /// coordinator keep. With `marks`, the token is issued under a second roster naming a relay, with these relay
  /// marks.
  init(
    trust: Fleet.Trust = .development, grant: EnrollmentGrant = EnrollmentScene.nodeGrant(),
    fixedKeys: String? = nil, deviceClockAhead: TimeInterval = 0, marks: [String: [RelayUse]]? = nil
  ) throws {
    self.grant = grant
    fleet = try Fleet(trust: trust, keys: fixedKeys.map { .fixed($0) } ?? .shared)
    let fleet = fleet
    chain = try [fleet.roster] + (marks.map { [try fleet.relayRoster(after: fleet.roster, marks: $0)] } ?? [])
    scene = try EnrollmentScene(fleet: fleet)
    bundle = try scene.issue(grant, chain: chain).bundle
    fleet.clock.advance(by: deviceClockAhead)
    directory = try TemporaryDirectory()
    if let fixedKeys {
      try SoftwareCompositeSigningKey.fixed("\(fixedKeys)/node").writeAsNodeKey(in: directory.path)
      try EnrollmentFiles(stateDirectory: directory.path).markTakenUp(at: fleet.clock.unixSeconds)
    }
    database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    clockGuard = try NodeClocks.worker(following: fleet.clock).clockGuard(on: database)
    let served = (key: scene.authorityKey.rawRepresentation, prekey: scene.prekeyObject)
    let rosters = chain.map(\.encoded)
    let clock = fleet.clock
    coordinator.state.withLock {
      $0.authority = served
      $0.rosters = rosters
      $0.clock = clock
      $0.clockAheadMilliseconds = -Int64(deviceClockAhead * 1_000)
    }
  }

  var files: EnrollmentFiles { EnrollmentFiles(stateDirectory: directory.path) }

  /// An enrollment as a fresh start of the worker makes it: it knows only what the state directory holds.
  func enrollment(
    adoptionLimit: Int = EnrollmentFiles.adoptionLimit,
    clockOffsetRefuseMilliseconds: Int64 = WorkerLimits.standard.clockOffsetRefuseMilliseconds
  ) -> WorkerEnrollment {
    WorkerEnrollment(
      stateDirectory: directory.path, database: database, transport: coordinator, clockGuard: clockGuard,
      clockOffsetRefuseMilliseconds: clockOffsetRefuseMilliseconds, alerts: alerts.sink, logger: log.logger,
      adoptionLimit: adoptionLimit)
  }

  func handOff(_ line: String? = nil, atConsole: Bool = false) throws {
    try files.handOff(
      EnrollmentHandoff(
        bundle: line ?? bundle.line, nodeID: "mac-10", keyStorage: .software, confirmedAtConsole: atConsole))
  }

  /// The request the device made, as it keeps it.
  func pending() throws -> PendingEnrollment {
    try PendingEnrollment(restoring: try #require(try files.request()))
  }

  /// The operator approves the request with the words the device shows; the authority publishes the roster, then
  /// the response.
  @discardableResult
  func approve() throws -> EnrollmentApproval {
    let approval = try scene.approve(try pending(), grant: grant, chain: chain)
    let roster = approval.roster.encoded
    let response = approval.response
    let requestID = try pending().requestID
    coordinator.state.withLock {
      $0.rosters.append(roster)
      $0.responses[requestID] = response
    }
    return approval
  }

  /// The answer to the request kept, signed and sealed as the authority signs and seals one, carrying `roster` and a
  /// checkpoint naming it at `version`: a roster this engine's authority never writes, as a newer engine's might.
  func response(carrying roster: Data, version: UInt64) throws -> Data {
    let pending = try pending()
    let checkpoint = try fleet.signByDevelopmentKey(
      .rosterCheckpoint,
      body: JSONEncoder().encode(CheckpointBody(rosterHash: try SignedObject(parsing: roster).contentHash)),
      audience: RosterVerifier.audience, rosterVersion: version)
    let plaintext = try JSONEncoder().encode(
      EnrollmentResponsePlaintext(
        trust: try #require(ResponseTrust(fleet.fleetTrust)), id: pending.claim.id, roster: roster,
        checkpoint: checkpoint))
    let uniqueID = SignedObjectHeader.newUniqueID()
    let sealed = try SealedBox.seal(
      plaintext, to: [try #require(pending.claim.replyRecipient)],
      binding: EnrollmentResponse.binding(
        fleetID: Fleet.fleetID, signer: .developmentKey, uniqueID: uniqueID))
    let issued = fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .enrollmentResponse,
      fleetID: Fleet.fleetID, uniqueID: uniqueID, issuedAt: issued, expiresAt: issued + 3600, epoch: 1,
      rosterVersion: version, signer: .developmentKey, audience: EnrollmentResponse.audience)
    return try SignedObject.sign(
      header: header,
      body: JSONEncoder().encode(
        EnrollmentResponseBody(requestID: pending.requestID, requestHash: pending.claim.hash, sealed: sealed)),
      signers: [.identity(.developmentKey, fleet.developmentKey)]
    ).encoded
  }

  /// `document`, with a member this engine does not know, signed by the development key as the successor of the
  /// roster at `replacing`.
  func rosterForANewerEngine(_ document: RosterDocument, replacing version: UInt64) throws -> Data {
    var json = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any])
    json["future_rule"] = true
    return try fleet.signByDevelopmentKey(
      .roster, body: JSONSerialization.data(withJSONObject: json), audience: RosterVerifier.audience,
      rosterVersion: version)
  }

  /// Steps `enrollment` until it waits or ends, at most `limit` steps.
  @discardableResult
  func settle(_ enrollment: inout WorkerEnrollment, limit: Int = 20) async throws -> EnrollmentProgress {
    for _ in 0..<limit {
      let progress = try await enrollment.advance()
      if progress != .advanced { return progress }
    }
    return .advanced
  }

  var pinned: (nodeID: String, publicKey: Data)? { get throws { try NodeIdentity.pinnedNode(in: database) } }

  /// The names in the state directory, without the database's own files.
  var names: Set<String> {
    get throws {
      Set(
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
          !$0.hasPrefix("worker.sqlite") && $0 != "snapshots"
        })
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aWorkerThatIsNotEnrolledWaitsForABundle() async throws {
  let enrolling = try Enrolling()
  #expect(
    try WorkerEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database))
  var enrollment = enrolling.enrollment()
  #expect(try await enrollment.advance() == .wait)
  #expect(try await enrollment.advance() == .wait)
  #expect(enrolling.log.entries("awaiting_enrollment").count == 1)
  #expect(try enrolling.names.isEmpty)
}

/// A directory with a pinned id, or one holding a trust file without a pinned id, never enrolls.
@Test(.timeLimit(.minutes(1))) func onlyAnEmptyStateDirectoryEnrolls() throws {
  let initialized = try TemporaryDirectory()
  let fleet = try Fleet()
  try pinNode(in: initialized.path)
  let database = try StateDatabase.open(WorkerDatabase.kind, in: initialized.path, at: Fleet.start)
  #expect(try !WorkerEnrollment.isNeeded(stateDirectory: initialized.path, database: database))
  let trusted = try TemporaryDirectory()
  try fleet.writeTrustFile(in: trusted.path)
  let other = try StateDatabase.open(WorkerDatabase.kind, in: trusted.path, at: Fleet.start)
  #expect(try !WorkerEnrollment.isNeeded(stateDirectory: trusted.path, database: other))
}

/// Fixes the keys, and so the fingerprint words, of the test below, so that no run draws a word the enrollment
/// logs as a value (`true`, a reason, a source). Another label gives other words: that test says so if one is such
/// a value, and a label whose words are none is to be found for it.
private let fingerprintKeys = "words-0"

@Test(.timeLimit(.minutes(1))) func aWorkerEnrollsFromABundleAndWritesOnlyOnceEverythingVerifies()
  async throws
{
  for trust in [Fleet.Trust.production, .development] {
    let enrolling = try Enrolling(trust: trust, fixedKeys: fingerprintKeys)
    try enrolling.handOff()
    var enrollment = enrolling.enrollment()
    #expect(try await enrolling.settle(&enrollment) == .wait)
    // The request is made and held; the bundle, which holds the token, is gone.
    let pending = try enrolling.pending()
    #expect(try !enrolling.names.contains(EnrollmentFiles.handoffName))
    #expect(try enrolling.directory.mode(of: enrolling.directory.file(EnrollmentFiles.requestName)) == 0o600)
    #expect(try enrolling.directory.mode(of: enrolling.directory.file(EnrollmentFiles.replyKeyName)) == 0o600)
    // Only an operator device keeps its coordinator's address: a worker is given it each time it starts.
    #expect(try !enrolling.names.contains(EnrollmentFiles.coordinatorName))
    #expect(pending.claim.id == "mac-10")
    #expect(pending.claim.identityKey.protection == KeyProtection(mldsa: .software, ecdsa: .software))
    #expect(pending.claim.confirmation == .remote)
    #expect(enrolling.coordinator.state.withLock { $0.envelopes } == [pending.envelope.encoded])
    #expect(try enrolling.pinned == nil)
    #expect(try !enrolling.names.contains(FleetTrustFile.name))

    let approval = try enrolling.approve()
    #expect(try await enrolling.settle(&enrollment) == .enrolled)
    #expect(enrolling.log.entries("enrollment_failed").map(\.metadata).isEmpty)
    let key = try NodeKeyFile.load(at: NodeKeyFile.path(in: enrolling.directory.path))
    #expect(try enrolling.pinned?.nodeID == "mac-10")
    #expect(try enrolling.pinned?.publicKey == key.publicKey.rawRepresentation)
    #expect(key.publicKey.rawRepresentation == pending.claim.identityKey.publicKey)
    #expect(
      try FleetTrustFile.encode(try FleetTrustFile.load(from: enrolling.directory.path))
        == FleetTrustFile.encode(enrolling.fleet.fleetTrust))
    let stored = try RosterStore(
      database: enrolling.database, trust: enrolling.fleet.fleetTrust, clock: enrolling.fleet.clock
    ).load()
    #expect(stored.chainLength == 2)
    #expect(stored.held?.head.contentHash == approval.roster.contentHash)
    #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
    let events = try enrolling.database.withConnection { try $0.events() }
    #expect(events.map(\.event) == [.enrollmentCompleted])
    #expect(events.first?.reason == pending.requestID.lowercased)

    let messages = enrolling.log.messages.filter { $0.hasPrefix("enrollment_") || $0 == "roster_adopted" }
    #expect(
      messages == [
        "enrollment_started", "enrollment_clock_offset", "enrollment_fingerprint_ready", "roster_adopted",
        "roster_adopted", "enrollment_completed",
      ])
    #expect(
      enrolling.log.entries("enrollment_fingerprint_ready").first?.metadata == [
        "request_id": "\(pending.requestID.lowercased)"
      ])
    #expect(
      enrolling.log.entries("enrollment_completed").first?.metadata == [
        "node_id": "mac-10", "request_id": "\(pending.requestID.lowercased)", "roster_version": "2",
        "relay": "none",
      ])
    #expect(
      enrolling.log.entries("roster_adopted").map { $0.metadata["source"] } == ["enrollment", "enrollment"])
    // The token and the words are never logged.
    let logged = enrolling.log.all.map { "\($0.message) \($0.metadata)" }.joined()
    #expect(!logged.contains(enrolling.bundle.line))
    let collisions = CapturedLog.found(
      pending.fingerprint.words,
      in: enrolling.log.all.map { (level: $0.level, message: "", metadata: $0.metadata) })
    #expect(
      collisions.isEmpty,
      "\(trust) fingerprint words logged as metadata values: \(collisions.sorted()). Either one leaked, or the engine now logs a fixed value that is one of the words of the fixed keys \"\(fingerprintKeys)\": choose other keys."
    )
    #expect(enrolling.log.logged(anyOf: pending.fingerprint.words).isEmpty)
    #expect(enrolling.alerts.all.isEmpty)
    // The enrolled worker loads as any other.
    #expect(
      try NodeIdentity.load(stateDirectory: enrolling.directory.path, database: enrolling.database).nodeID
        == "mac-10")
    #expect(
      try !WorkerEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database))
  }
}

@Test(.timeLimit(.minutes(1))) func theDeviceReportsAConsoleConfirmationOnlyWhenTold() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff(atConsole: true)
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  #expect(try enrolling.pending().claim.confirmation == .localConsole)
  #expect(enrolling.log.entries("enrollment_started").first?.metadata["confirmation"] == "at_console")
}

/// The directory requests are signed by the new key: under version 0 first, then the newest version received.
@Test(.timeLimit(.minutes(1))) func theWorkerCatchesUpTheChainSignedByItsNewKey() async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.perReply = 1 }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  let requests = try enrolling.coordinator.state.withLock { $0.directoryRequests }.map {
    try SignedObject(parsing: $0)
  }
  #expect(requests.map(\.header.rosterVersion) == [0, 1])
  let key = try NodeKeyFile.load(at: NodeKeyFile.path(in: enrolling.directory.path))
  for request in requests {
    #expect(request.header.objectType == .directoryRequest)
    #expect(request.header.signer == .rosterKey("mac-10"))
    try key.publicKey.verify(
      try #require(request.signatures.first).signature, for: request.signatureInput,
      context: request.header.objectType.signatureContext(major: request.header.protocolVersion.major))
  }
}

/// The bundle carries no relay mark: the worker learns the marks it carries from the roster it adopts, and logs them
/// with `enrollment_completed`. A replacement carries the marks of the identity it supersedes, not those of another
/// marked identity (issue #215).
@Test(.timeLimit(.minutes(1))) func theWorkerLogsTheRelayMarksTheRosterGivesIt() async throws {
  let enrolling = try Enrolling(
    grant: EnrollmentScene.nodeGrant(supersedes: Fleet.mac),
    marks: [Fleet.mac: [.route, .push], Fleet.otherMac: [.push]])
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  #expect(enrolling.log.entries("enrollment_completed").first?.metadata["relay"] == "route,push")
}

/// The worker judges the enrollment by its mark and signs its directory requests at what its clock reads: with its
/// clock turned back within the limit, each request is issued at the clock, not the mark.
@Test(.timeLimit(.minutes(1))) func theWorkerSignsItsDirectoryRequestsAtItsClockNotItsMark() async throws {
  let enrolling = try Enrolling()
  enrolling.fleet.clock.advance(by: 300)
  #expect(enrolling.clockGuard.status.state == .ok)
  enrolling.fleet.clock.advance(by: -4)
  #expect(enrolling.clockGuard.status.state == .holding)
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  let issued = try enrolling.coordinator.state.withLock { $0.directoryRequests }.map {
    try SignedObject(parsing: $0).header.issuedAt
  }
  #expect(!issued.isEmpty)
  #expect(issued.allSatisfy { $0 == Fleet.start + 296 })
}

/// A restart after any step resumes from what the state directory holds; the answer is fetched again.
@Test(.timeLimit(.minutes(1))) func aRestartAtEachStepResumesTheEnrollment() async throws {
  let enrolling = try Enrolling(trust: .production)
  enrolling.coordinator.state.withLock { $0.perReply = 1 }
  try enrolling.handOff()
  var steps = 0
  var approved = false
  while steps < 40 {
    // Every step on a fresh enrollment: what a restart knows.
    var enrollment = enrolling.enrollment()
    let progress = try await enrollment.advance()
    steps += 1
    if progress == .enrolled { break }
    if progress == .wait, !approved {
      try enrolling.approve()
      approved = true
    }
  }
  #expect(try enrolling.pinned?.nodeID == "mac-10")
  #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
  #expect(enrolling.log.entries("enrollment_completed").count == 1)
}

/// A key and reply key a step left behind before the request was kept are the ones the request carries.
@Test(.timeLimit(.minutes(1))) func keysMadeBeforeARestartAreUsedAgain() async throws {
  let enrolling = try Enrolling()
  // The bundle was taken up before the keys were made, as the enrollment takes its steps.
  try enrolling.files.markTakenUp(at: enrolling.fleet.clock.unixSeconds)
  let key = try NodeKeyFile.create(at: NodeKeyFile.path(in: enrolling.directory.path))
  let replyKey = try enrolling.files.replyKey()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  let pending = try enrolling.pending()
  #expect(pending.claim.identityKey.publicKey == key.publicKey.rawRepresentation)
  #expect(pending.claim.replyKey == replyKey.publicKeyRepresentation)
}

/// After the adoption is kept, each write a restart finds done is skipped: here the chain and id are stored and the
/// trust file is not yet written.
@Test(.timeLimit(.minutes(1))) func aRestartBetweenTheFinalWritesFinishesThem() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  // Steps until the chain and the id are stored.
  for _ in 0..<10 where try enrolling.pinned == nil { #expect(try await enrollment.advance() == .advanced) }
  #expect(try !enrolling.names.contains(FleetTrustFile.name))
  #expect(try enrolling.names.contains(EnrollmentFiles.adoptedName))
  #expect(
    try WorkerEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database))
  var restarted = enrolling.enrollment()
  #expect(try await enrolling.settle(&restarted) == .enrolled)
  #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
  #expect(enrolling.log.entries("enrollment_completed").count == 1)
}

/// What each refusal leaves: nothing of the enrollment, the node key included, and the worker waiting again.
private func expectNothingWritten(_ enrolling: Enrolling, reason: String) throws {
  #expect(enrolling.log.entries("enrollment_failed").last?.metadata["reason"].map { "\($0)" } == reason)
  #expect(try enrolling.names.isEmpty)
  #expect(try enrolling.pinned == nil)
  #expect(
    try WorkerEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database))
}

/// A worker pins no identity that may route as the coordinator: the enrollment ends, and nothing of it stays.
@Test(.timeLimit(.minutes(1))) func anIdentityThatMayRouteIsNotPinnedAsAWorker() async throws {
  let enrolling = try Enrolling(
    grant: EnrollmentGrant(
      kind: .node, id: "mac-10", owner: "operator", deviceClass: "mac", labels: ["macos"],
      bindings: ["worker", "coordinator"].map { RoleBinding(role: $0, scope: nil, expires: nil) },
      capacityCaps: Fleet.defaultCaps, supersedes: nil))
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "node_route_held")
  #expect(enrolling.log.entries("enrollment_completed").isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aBundleThatDoesNotPinTheServedKeyEndsTheEnrollment() async throws {
  let enrolling = try Enrolling()
  var fields = enrolling.bundle.line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
  fields[3] = Data(repeating: 7, count: 32).base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  try enrolling.handOff(fields.joined(separator: ":"))
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "authority_key_mismatch")
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
  // Waiting again, for another bundle.
  #expect(enrolling.log.messages.suffix(2) == ["enrollment_failed", "awaiting_enrollment"])
}

/// A chain whose minimum this engine does not meet means an outdated binary, not an altered answer: the
/// enrollment ends as any refusal does, so another bundle is needed, naming both versions and raising no alert.
@Test(.timeLimit(.minutes(1))) func aRosterNeedingANewerEngineEndsTheEnrollmentWithoutAnAlert() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  var genesis = enrolling.fleet.roster.document
  genesis.minimumEngineVersion = "99.0.0"
  let served = try enrolling.fleet.signByDevelopmentKey(
    .roster, body: JSONEncoder().encode(genesis), audience: RosterVerifier.audience, rosterVersion: 0)
  enrolling.coordinator.state.withLock { $0.rosters[0] = served }
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "engine_too_old")
  #expect(
    enrolling.log.entries("enrollment_failed").last?.metadata["detail"].map { "\($0)" }
      == "the roster needs engine 99.0.0 or later; this engine is \(SemanticVersion.engine)")
  #expect(enrolling.alerts.all.isEmpty)
}

/// The same for the response's own roster, even with a member this engine does not know: its minimum is read before
/// the rest of it, once the response's signature verified.
@Test(.timeLimit(.minutes(1))) func aResponseRosterForANewerEngineEndsTheEnrollmentWithoutAnAlert()
  async throws
{
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  var head = enrolling.fleet.roster.document
  head.version = 2
  head.previousHash = enrolling.fleet.roster.contentHash
  head.minimumEngineVersion = "99.0.0"
  let roster = try enrolling.rosterForANewerEngine(head, replacing: 1)
  let response = try enrolling.response(carrying: roster, version: 2)
  let requestID = try enrolling.pending().requestID
  enrolling.coordinator.state.withLock {
    $0.rosters.append(roster)
    $0.responses[requestID] = response
  }
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "engine_too_old")
  #expect(
    enrolling.log.entries("enrollment_failed").last?.metadata["detail"].map { "\($0)" }
      == "the roster needs engine 99.0.0 or later; this engine is \(SemanticVersion.engine)")
  #expect(enrolling.alerts.all.isEmpty)
}

/// Catch-up keeps a roster this engine is too old to decode, for the chain's checks to report, rather than dropping
/// it and refusing the chain as altered.
@Test(.timeLimit(.minutes(1))) func aChainRosterForANewerEngineIsReportedNotDropped() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  var genesis = enrolling.fleet.roster.document
  genesis.minimumEngineVersion = "99.0.0"
  let served = try enrolling.rosterForANewerEngine(genesis, replacing: 0)
  enrolling.coordinator.state.withLock { $0.rosters[0] = served }
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "engine_too_old")
  #expect(
    enrolling.log.entries("enrollment_failed").last?.metadata["detail"].map { "\($0)" }
      == "the roster needs engine 99.0.0 or later; this engine is \(SemanticVersion.engine)")
  #expect(enrolling.alerts.all.isEmpty)
}

/// A chain roster whose minimum this engine meets but which it cannot decode is dropped as catch-up places it, as
/// before: the enrollment ends as it does when the coordinator never serves that roster.
@Test(.timeLimit(.minutes(1))) func aChainRosterThisEngineMeetsButCannotDecodeIsDropped() async throws {
  /// The reason the enrollment ends for, and the alerts' reasons, once the genesis is served undecodable or not at
  /// all.
  func refusal(servingUndecodable: Bool) async throws -> (reason: String?, alerts: [String]) {
    let enrolling = try Enrolling()
    try enrolling.handOff()
    var enrollment = enrolling.enrollment()
    try await enrolling.settle(&enrollment)
    try enrolling.approve()
    let undecodable = try enrolling.rosterForANewerEngine(enrolling.fleet.roster.document, replacing: 0)
    enrolling.coordinator.state.withLock { state in
      if servingUndecodable { state.rosters[0] = undecodable } else { state.rosters.removeFirst() }
    }
    #expect(try await enrolling.settle(&enrollment) == .wait)
    let alerts = enrolling.alerts.all.compactMap { alert -> String? in
      guard case .enrollmentResponseRefused(_, let reason) = alert else { return nil }
      return reason
    }
    return (enrolling.log.entries("enrollment_failed").last?.metadata["reason"].map { "\($0)" }, alerts)
  }
  let dropped = try await refusal(servingUndecodable: true)
  let withheld = try await refusal(servingUndecodable: false)
  #expect(dropped.reason != nil)
  #expect(dropped.reason == withheld.reason)
  #expect(dropped.alerts == withheld.alerts)
  #expect(dropped.alerts.count == 1)
}

/// A chain roster whose minimum is not a version is kept too, and refused as a node refuses it, with the alert.
@Test(.timeLimit(.minutes(1))) func aChainRosterWithAMalformedMinimumIsRefusedAsANodeRefusesIt()
  async throws
{
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  let requestID = try enrolling.pending().requestID
  var genesis = enrolling.fleet.roster.document
  genesis.minimumEngineVersion = "0.1"
  let served = try enrolling.rosterForANewerEngine(genesis, replacing: 0)
  enrolling.coordinator.state.withLock { $0.rosters[0] = served }
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "invalid_engine_version")
  #expect(
    enrolling.alerts.all == [
      .enrollmentResponseRefused(requestID: requestID, reason: "invalid_engine_version")
    ])
}

/// Only the engine's version is excused from the alert: a chain roster refused for anything else is an altered
/// answer.
@Test(.timeLimit(.minutes(1))) func aChainRosterSignedWithAWrongKeyRaisesTheAlert() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  let requestID = try enrolling.pending().requestID
  let genuine = try SignedObject(parsing: enrolling.fleet.roster.encoded)
  let served = try SignedObject.sign(
    header: genuine.header, body: genuine.body,
    signers: [.identity(.developmentKey, try SoftwareCompositeSigningKey())]
  ).encoded
  enrolling.coordinator.state.withLock { $0.rosters[0] = served }
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try expectNothingWritten(enrolling, reason: "invalid_signature")
  #expect(
    enrolling.alerts.all == [
      .enrollmentResponseRefused(requestID: requestID, reason: "invalid_signature")
    ])
}

// MARK: The clock offset at enrollment

/// The `enrollment_clock_offset` entries logged, as their offset, bound and limit in milliseconds, and level.
private func clockOffsets(_ enrolling: Enrolling) -> [[String]] {
  enrolling.log.entries("enrollment_clock_offset").map { entry in
    ["offset_milliseconds", "bound_milliseconds", "limit_milliseconds"].map {
      entry.metadata[$0].map { "\($0)" } ?? "none"
    } + ["\(entry.level)"]
  }
}

/// A worker whose clock is certainly further from the coordinator's than its refuse limit, either way, ends the
/// enrollment when it reads the authority, before it makes a key or sends anything, so the token's slot stays open
/// for the same bundle once the clock is set right. It logs the offset, the coordinator's clock less its own.
/// At the edges: the coordinator 5001 ms ahead leaves the offset's highest bound, the worker's clock less the
/// coordinator's, at -5000; 5001 ms behind leaves its lowest at 5000.
@Test(.timeLimit(.minutes(1)), arguments: [6_000, -6_000, 5_001, -5_001] as [Int64])
func aWorkerWhoseClockIsBeyondItsLimitEndsTheEnrollmentBeforeSendingAnything(ahead: Int64) async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.clockAheadMilliseconds = ahead }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(clockOffsets(enrolling) == [["\(ahead)", "1", "5000", "warning"]])
  try expectNothingWritten(enrolling, reason: "clock_offset_exceeded")
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
}

/// Within the limit, or not certainly beyond it for a slow answer, the worker sends its request, with the offset
/// logged: the midpoint of what the exchange allows, and how far from it the offset may be. A midpoint past the
/// limit stops nothing while the offset may still be within it, and an offset 1 ms short of either edge sends.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (4_000, 0, "4000", "1"), (6_000, 4, "4000", "2001"), (8_000, 4, "6000", "2001"),
    (7_000, 2, "6000", "1001"),
    (5_000, 0, "5000", "1"), (-5_000, 0, "-5000", "1"),
  ] as [(Int64, TimeInterval, String, String)])
func aWorkerNotCertainlyBeyondItsLimitSendsItsRequest(
  ahead: Int64, takes: TimeInterval, offset: String, bound: String
) async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock {
    $0.clockAheadMilliseconds = ahead
    $0.answerTakes = takes
  }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(clockOffsets(enrolling) == [[offset, bound, "5000", "info"]])
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
  #expect(enrolling.log.entries("enrollment_failed").isEmpty)
}

/// The limit is the worker's own `clock_offset_refuse_milliseconds`.
@Test(.timeLimit(.minutes(1))) func aWorkerEnrollsWithinItsOwnRefuseLimit() async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.clockAheadMilliseconds = 4_000 }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment(clockOffsetRefuseMilliseconds: 3_000)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(clockOffsets(enrolling) == [["4000", "1", "3000", "warning"]])
  try expectNothingWritten(enrolling, reason: "clock_offset_exceeded")
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
}

/// An authority's answer without the coordinator's times, as an older coordinator's, or with times no offset fits,
/// a hold longer than the wait, measures nothing and stops nothing: `enrollment_clock_unmeasured` says why.
@Test(.timeLimit(.minutes(1)), arguments: [("absent", 0), ("impossible", 5)] as [(String, Int64)])
func anAuthorityAnswerWithoutUsableTimesMeasuresNothing(reason: String, holds: Int64) async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock {
    if reason == "absent" { $0.clock = nil }
    $0.holdsMilliseconds = holds
  }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(clockOffsets(enrolling).isEmpty)
  let unmeasured = enrolling.log.entries("enrollment_clock_unmeasured")
  #expect(unmeasured.map { $0.metadata["reason"].map { "\($0)" } } == [reason])
  #expect(unmeasured.map(\.level) == [.info])
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
}

/// A worker whose own clock is hours off stops on the clock offset, before it checks the authority's prekey, which
/// by that clock is not yet valid, or has expired.
@Test(.timeLimit(.minutes(1)), arguments: [-3 * 3_600, 49 * 3_600] as [TimeInterval])
func aWorkerHoursOffStopsOnTheClockOffsetBeforeThePrekey(deviceClockAhead: TimeInterval) async throws {
  let enrolling = try Enrolling(deviceClockAhead: deviceClockAhead)
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(clockOffsets(enrolling) == [["\(-Int64(deviceClockAhead * 1_000))", "1", "5000", "warning"]])
  try expectNothingWritten(enrolling, reason: "clock_offset_exceeded")
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
}

@Test(.timeLimit(.minutes(1))) func aRequestTheCoordinatorRefusesEndsTheEnrollment() async throws {
  for reason in ["token_not_open", "token_used", "invalid_request"] {
    let enrolling = try Enrolling()
    enrolling.coordinator.state.withLock {
      $0.requestRefusal = CoordinatorProblem(status: 403, reason: reason)
    }
    try enrolling.handOff()
    var enrollment = enrolling.enrollment()
    try await enrolling.settle(&enrollment)
    try expectNothingWritten(enrolling, reason: reason)
  }
}

/// A denied or expired request is one the coordinator no longer holds.
@Test(.timeLimit(.minutes(1))) func aRequestNoLongerHeldEndsTheEnrollment() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  let requestID = try enrolling.pending().requestID
  enrolling.coordinator.state.withLock { $0.envelopes = [] }
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "request_not_held")
  #expect(
    enrolling.log.entries("enrollment_failed").last?.metadata["request_id"].map { "\($0)" }
      == requestID.lowercased)
}

/// The worker waits through outages, and gives up once the token's window has passed.
@Test(.timeLimit(.minutes(1))) func anUnansweredRequestEndsWhenItsTokenHasClosed() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  enrolling.coordinator.state.withLock { $0.unreachable = true }
  enrolling.fleet.clock.advance(by: TimeInterval(WorkerEnrollment.tokenWindow + 1))
  #expect(try await enrollment.advance() == .wait)
  #expect(try enrolling.names.contains(EnrollmentFiles.sentName))
  enrolling.coordinator.state.withLock { $0.unreachable = false }
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "enrollment_expired")
}

/// The window runs from when the bundle was first taken up, across restarts: a worker restarting while it waits does
/// not wait longer.
@Test(.timeLimit(.minutes(1))) func theTokenWindowRunsFromTheFirstTakeUpAcrossRestarts() async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.authority = nil }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  enrolling.fleet.clock.advance(by: TimeInterval(WorkerEnrollment.tokenWindow - 10))
  var restarted = enrolling.enrollment()
  #expect(try await enrolling.settle(&restarted) == .wait)
  enrolling.fleet.clock.advance(by: 11)
  var again = enrolling.enrollment()
  try await enrolling.settle(&again)
  try expectNothingWritten(enrolling, reason: "enrollment_expired")
}

@Test(.timeLimit(.minutes(1))) func anAuthorityNeverPublishedEndsTheEnrollmentOnceTheTokenHasClosed()
  async throws
{
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.authority = nil }
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(try enrolling.names == [EnrollmentFiles.handoffName, EnrollmentFiles.takenUpName])
  enrolling.fleet.clock.advance(by: TimeInterval(WorkerEnrollment.tokenWindow + 1))
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "enrollment_expired")
}

/// A response that fails its checks raises the alert, writes nothing and ends the enrollment.
@Test(.timeLimit(.minutes(1))) func aResponseThatFailsItsChecksIsRefusedAndRaised() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  let pending = try enrolling.pending()
  // The authority's answer to another device's request, stored under this one.
  let (otherBundle, _) = try enrolling.scene.issue(EnrollmentScene.nodeGrant(id: "mac-11"))
  let other = try enrolling.scene.device(otherBundle, id: "mac-11").pending
  let foreign = try enrolling.scene.approve(other, grant: EnrollmentScene.nodeGrant(id: "mac-11")).response
  enrolling.coordinator.state.withLock { $0.responses[pending.requestID] = foreign }
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "request_mismatch")
  #expect(
    enrolling.alerts.all == [
      .enrollmentResponseRefused(requestID: pending.requestID, reason: "request_mismatch")
    ])
}

/// A coordinator that withholds the rosters leaves the chain short of the response's roster, which is refused.
@Test(.timeLimit(.minutes(1))) func aChainTheCoordinatorWithholdsIsRefused() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  enrolling.coordinator.state.withLock { $0.withholding = true }
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "chain_mismatch")
  #expect(enrolling.alerts.all.count == 1)
}

/// What is adopted is bounded as it is caught up and again as it is kept: rosters past what the adoption file can
/// hold end the enrollment at once, before the worker asks for more or writes the file.
@Test(.timeLimit(.minutes(1))) func anAdoptionLargerThanItsFileMayBeIsRefused() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment(adoptionLimit: enrolling.fleet.roster.encoded.count)
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  enrolling.coordinator.state.withLock { $0.perReply = 1 }
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "adoption_too_large")
  #expect(enrolling.coordinator.state.withLock { $0.directoryRequests.count } == 1)

  let files = EnrollmentFiles(stateDirectory: enrolling.directory.path, adoptionLimit: 100)
  #expect(throws: EnrollmentFileError.tooLarge(path: files.path(EnrollmentFiles.adoptedName))) {
    try files.storeAdopted(
      AdoptedEnrollment(
        trust: Data(count: 10), nodeID: "mac-10", requestID: UUID(), rosters: [Data(count: 60)]))
  }
  #expect(try enrolling.names.isEmpty)
}

/// A coordinator that answers with rosters the worker holds already, again and again, leaves the chain short, which
/// is refused: the worker never asks forever.
@Test(.timeLimit(.minutes(1))) func aCoordinatorRedeliveringOldRostersEndsTheEnrollment() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  // The first reply brings the genesis roster; every later one, only that roster again.
  enrolling.coordinator.state.withLock { $0.redelivering = true }
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "chain_mismatch")
  #expect(enrolling.coordinator.state.withLock { $0.directoryRequests.count } <= 3)
}

/// A trust file that is not the one the enrollment adopted is refused once the id is pinned: the worker stops,
/// keeping it and the adoption, rather than run under trust it never verified.
@Test(.timeLimit(.minutes(1))) func aTrustFileOtherThanTheAdoptedOneStopsTheWorker() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  for _ in 0..<10 where try enrolling.pinned == nil { _ = try await enrollment.advance() }
  try FleetTrustFile.create(
    FleetTrust(
      fleetID: UUID(),
      rosters: .insecureDevelopment(developmentKey: try SoftwareCompositeSigningKey().publicKey)),
    in: enrolling.directory.path)
  let trustFile = FleetTrustFile.path(in: enrolling.directory.path)
  let held = try Data(contentsOf: URL(fileURLWithPath: trustFile))
  var restarted = enrolling.enrollment()
  await #expect(
    throws: WorkerStartupError.trust(
      .malformed(path: trustFile, reason: "it is not the trust this enrollment adopted"))
  ) { try await restarted.advance() }
  #expect(try Data(contentsOf: URL(fileURLWithPath: trustFile)) == held)
  #expect(try enrolling.names.contains(EnrollmentFiles.adoptedName))
  #expect(enrolling.log.entries("enrollment_completed").count == 1)
}

/// The id is pinned only with the key the roster lists for it: a node key file replaced since the request was made
/// stops the worker before anything is stored.
@Test(.timeLimit(.minutes(1))) func aNodeKeyReplacedSinceTheRequestIsNotPinned() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  let keyFile = NodeKeyFile.path(in: enrolling.directory.path)
  try enrolling.files.remove(NodeKeyFile.name)
  _ = try NodeKeyFile.create(at: keyFile)
  await #expect(
    throws: WorkerStartupError.adoption("the node key is not the key the roster lists for mac-10")
  ) {
    try await enrolling.settle(&enrollment)
  }
  #expect(try enrolling.pinned == nil)
  #expect(try !enrolling.names.contains(FleetTrustFile.name))
}

/// A software key is never made beside a Secure Enclave key file, which the worker would take as its key once
/// enrolled: the enrollment ends.
@Test(.timeLimit(.minutes(1))) func aSoftwareKeyIsNotMadeBesideAHardwareKeyFile() async throws {
  let enrolling = try Enrolling()
  // Left by this enrollment, after it took the bundle up: any key there before is refused first.
  try enrolling.files.markTakenUp(at: enrolling.fleet.clock.unixSeconds)
  try OwnerOnlyPath.writeNew(enrolling.directory.file(HardwareNodeKey.name), contents: Data("blobs".utf8))
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "key_storage_conflict")
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
}

/// A node key the enrollment did not make, with no id pinned, is neither used nor removed: the enrollment ends before
/// any request is made, and the key stays for the operator.
@Test(.timeLimit(.minutes(1))) func aNodeKeyNoIdIsPinnedForIsKeptAndRefusedByAWorker() async throws {
  for name in [NodeKeyFile.name, HardwareNodeKey.name] {
    let enrolling = try Enrolling()
    let path = enrolling.directory.file(name)
    try OwnerOnlyPath.writeNew(path, contents: Data("a node key".utf8))
    try enrolling.handOff()
    var enrollment = enrolling.enrollment()
    #expect(try await enrolling.settle(&enrollment) == .wait)
    #expect(enrolling.log.entries("enrollment_failed").last?.metadata["reason"] == "node_key_not_pinned")
    #expect(try enrolling.names == [name])
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("a node key".utf8))
    #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
    #expect(try enrolling.pinned == nil)
  }
}

/// A Secure Enclave that stopped the process while making the key is not asked again.
@Test(.timeLimit(.minutes(1))) func aHardwareKeyAttemptThatStoppedTheWorkerIsNotRepeated() async throws {
  let enrolling = try Enrolling()
  try enrolling.files.markHardwareKeyAttempt()
  try enrolling.files.handOff(
    EnrollmentHandoff(
      bundle: enrolling.bundle.line, nodeID: "mac-10", keyStorage: .hardware, confirmedAtConsole: false))
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try expectNothingWritten(enrolling, reason: "hardware_key_unavailable")
}

/// Once an id is pinned the enrollment cannot end: a damaged adoption stops the worker, naming the file, and keeps
/// it and the key for the operator.
@Test(.timeLimit(.minutes(1))) func aDamagedAdoptionOfAPinnedIdStopsTheWorker() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  for _ in 0..<10 where try enrolling.pinned == nil { _ = try await enrollment.advance() }
  try enrolling.files.remove(EnrollmentFiles.adoptedName)
  let adopted = enrolling.directory.file(EnrollmentFiles.adoptedName)
  try OwnerOnlyPath.writeNew(adopted, contents: Data("{".utf8))
  let kept = try enrolling.names
  #expect(kept.isSuperset(of: [NodeKeyFile.name, EnrollmentFiles.adoptedName]))
  var restarted = enrolling.enrollment()
  await #expect(throws: WorkerStartupError.enrollment(.malformed(path: adopted))) {
    try await restarted.advance()
  }
  #expect(try enrolling.names == kept)
  #expect(try enrolling.pinned?.nodeID == "mac-10")
  #expect(enrolling.log.entries("enrollment_failed").isEmpty)
}

/// A reply key the worker cannot read, for its permissions or the file system, stops the worker and keeps every
/// file, even after approval: only a reply key that is not one, by its tag or length, ends the enrollment.
@Test(.timeLimit(.minutes(1))) func aReplyKeyThatCannotBeReadStopsTheWorkerAndKeepsTheEnrollment()
  async throws
{
  let enrolling = try Enrolling()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  try enrolling.approve()
  let replyKey = enrolling.directory.file(EnrollmentFiles.replyKeyName)
  let kept = try enrolling.names
  for (mode, refusal) in [
    (mode_t(0o000), StorageError.io(path: replyKey, errno: EACCES)),
    (0o640, .insecurePermissions(path: replyKey)),
  ] {
    #expect(chmod(replyKey, mode) == 0)
    var restarted = enrolling.enrollment()
    await #expect(throws: WorkerStartupError.enrollment(.storage(refusal))) { try await restarted.advance() }
    #expect(try enrolling.names == kept)
  }
  #expect(chmod(replyKey, 0o600) == 0)
  var restarted = enrolling.enrollment()
  #expect(try await enrolling.settle(&restarted) == .enrolled)
  #expect(enrolling.log.entries("enrollment_failed").isEmpty)

  let damaged = try Enrolling()
  try damaged.handOff()
  var other = damaged.enrollment()
  try await damaged.settle(&other)
  let otherKey = damaged.directory.file(EnrollmentFiles.replyKeyName)
  try damaged.files.remove(EnrollmentFiles.replyKeyName)
  try OwnerOnlyPath.writeNew(otherKey, contents: Data("not a reply key".utf8))
  try damaged.approve()
  try await damaged.settle(&other)
  try expectNothingWritten(damaged, reason: "enrollment_state_malformed")
}

/// A Secure Enclave key whose file cannot be written is a storage failure of this host, not a Secure Enclave
/// without the key: it is told apart, so the worker stops rather than ending the enrollment.
@Test(
  .timeLimit(.minutes(1)),
  .enabled(if: hardwareTestsEnabled, "needs CEREBRYTE_HARDWARE_TESTS=1 and a Secure Enclave"))
func aHardwareKeyFileThatCannotBeWrittenIsAStorageFailure() throws {
  let directory = try TemporaryDirectory()
  do {
    _ = try HardwareNodeKey.loadOrCreate(at: directory.file("missing/\(HardwareNodeKey.name)"))
    Issue.record("a key file was written into a missing directory")
  } catch {
    guard case .hardwareKeyStorage(.io(_, errno: ENOENT)) = error else {
      Issue.record("expected a storage failure, got \(error)")
      return
    }
  }
}

private let hardwareTestsEnabled =
  ProcessInfo.processInfo.environment["CEREBRYTE_HARDWARE_TESTS"] == "1" && HardwareNodeKey.isAvailable

// MARK: The handoff

@Test(.timeLimit(.minutes(1))) func aBundleIsHandedOverOnceAndOnlyToADirectoryNotEnrolled() throws {
  let enrolling = try Enrolling()
  try enrolling.handOff()
  #expect(try enrolling.directory.mode(of: enrolling.directory.file(EnrollmentFiles.handoffName)) == 0o600)
  #expect(throws: EnrollmentFileError.underWay) { try enrolling.handOff() }
  let enrolled = try TemporaryDirectory()
  try enrolling.fleet.writeTrustFile(in: enrolled.path)
  #expect(throws: EnrollmentFileError.enrolled) {
    try EnrollmentFiles(stateDirectory: enrolled.path).handOff(
      EnrollmentHandoff(
        bundle: enrolling.bundle.line, nodeID: "mac-10", keyStorage: .software, confirmedAtConsole: false))
  }
}

/// `enroll` prints the words the authority shows the first half of, computed from the request the worker kept.
@Test(.timeLimit(.minutes(1))) func enrollLearnsTheWordsOnceTheCoordinatorHoldsTheRequest() async throws {
  let enrolling = try Enrolling()
  let clock = ManualSleepClock()
  #expect(await isEnded(enrolling.files.awaitRequest(within: .zero, polling: .seconds(1), clock: clock)))
  try enrolling.handOff()
  #expect(await isNotTakenUp(enrolling.files.awaitRequest(within: .zero, polling: .seconds(1), clock: clock)))
  var enrollment = enrolling.enrollment()
  try await enrolling.settle(&enrollment)
  guard
    case .sent(let requestID, let fingerprint) = await enrolling.files.awaitRequest(
      within: .zero, polling: .seconds(1), clock: clock)
  else {
    Issue.record("the request was not reported sent")
    return
  }
  let pending = try enrolling.pending()
  #expect(requestID == pending.requestID)
  let shown = try enrolling.scene.authority.receive(pending.envelope.encoded, chain: [enrolling.fleet.roster])
  #expect(fingerprint.words.prefix(6).elementsEqual(shown.fingerprint.words))
}

private func isEnded(_ outcome: HandoffOutcome) -> Bool {
  if case .ended = outcome { return true }
  return false
}

private func isNotTakenUp(_ outcome: HandoffOutcome) -> Bool {
  if case .notTakenUp = outcome { return true }
  return false
}

/// The check that no word is logged looks at messages and metadata values, never at metadata keys: a word that is
/// also a key (`source` is a word) is no leak, and a word in a value, alone or among others, is.
@Test(.timeLimit(.minutes(1))) func theWordCheckSeesValuesAndNotKeys() {
  typealias Entry = (level: Logger.Level, message: String, metadata: Logger.Metadata)
  let words = ["source", "abandon", "ability"]
  let keyOnly: [Entry] = [(.info, "roster_adopted", ["source": "enrollment", "roster_version": "2"])]
  #expect(CapturedLog.found(words, in: keyOnly).isEmpty)
  let leaks: [([Entry], Set<String>)] = [
    ([(.info, "x", ["reason": "source"])], ["source"]),
    ([(.info, "x", ["reason": "typed abandon, then ability"])], ["abandon", "ability"]),
    ([(.info, "x", ["outer": .dictionary(["inner": .array(["abandon"])])])], ["abandon"]),
    ([(.info, "abandon", [:])], ["abandon"]),
  ]
  for (entries, expected) in leaks {
    #expect(CapturedLog.found(words, in: entries) == expected)
  }
  #expect(CapturedLog.found(words, in: [(.info, "x", ["reason": "abandoned_ability"])]).isEmpty)
}

// MARK: - A clock stepped while enrolling

/// No boot clock: a start cannot tell time that passed from a step.
private struct NoBootClock: BootClock {
  func now() -> BootReading? { nil }
}

/// The coordinator a starting worker reaches: enrollment as ``EnrollmentCoordinator`` serves it, and nothing else.
private final class EnrollingCoordinator: CoordinatorTransport, EnrollmentTransport {
  let enrollment = EnrollmentCoordinator()

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await enrollment.send(call) }
  func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer { .unreachable }
}

/// A worker that stops while it waits for its approval and starts again on a clock stepped ahead still enrolls: the
/// step settles as the worker waits, before it has anything to measure its clock by, so the approval, signed on the
/// new time, is judged on it. Only once enrolled does its clock guard await the worker's measure (docs/spec/time.md,
/// "Limits").
@Test(.timeLimit(.minutes(1))) func aWorkerStartedOnAClockSteppedAheadWhileItWaitsStillEnrolls() async throws
{
  let fleet = try Fleet(keys: .shared)
  let scene = try EnrollmentScene(fleet: fleet)
  let directory = try TemporaryDirectory()
  let coordinator = EnrollingCoordinator()
  coordinator.enrollment.state.withLock {
    $0.authority = (key: scene.authorityKey.rawRepresentation, prekey: scene.prekeyObject)
    $0.rosters = [fleet.roster.encoded]
  }
  let files = EnrollmentFiles(stateDirectory: directory.path)
  try files.handOff(
    EnrollmentHandoff(
      bundle: try scene.issue().bundle.line, nodeID: "mac-10", keyStorage: .software,
      confirmedAtConsole: false))
  do {
    let database = try StateDatabase.open(
      WorkerDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    let clockGuard = try NodeClocks.worker(following: fleet.clock).clockGuard(on: database)
    var enrollment = WorkerEnrollment(
      stateDirectory: directory.path, database: database, transport: coordinator.enrollment,
      clockGuard: clockGuard,
      clockOffsetRefuseMilliseconds: WorkerLimits.standard.clockOffsetRefuseMilliseconds,
      alerts: CapturedAlerts().sink, logger: CapturedLog().logger)
    var progress = EnrollmentProgress.advanced
    for _ in 0..<20 where progress == .advanced { progress = try await enrollment.advance() }
    #expect(progress == .wait)
    #expect(try files.sentAt() != nil)
    try clockGuard.flush()
  }

  // It starts again 300 s ahead of its mark, which nothing tells from time passed: `unconfirmed`. The approval comes
  // within the token's 600 s, still further ahead of the old timeline than the 120 s any signed object may be.
  fleet.clock.advance(by: 300)
  let monotonic = ManualSleepClock()
  let clocks = NodeClocks(system: fleet.clock) { store in
    try ClockGuard(
      store: store, system: fleet.clock, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.workerMarkWriteInterval)
  }
  let log = CapturedLog()
  let path = directory.path
  let starting = Task {
    try await WorkerStartup.open(
      stateDirectory: path, coordinator: try CoordinatorAddress(CoordinatorAddress.standard),
      transport: coordinator,
      systemReserveBytes: nil, alertThresholds: .standard, limits: .standard,
      detector: FixedCapacityDetector(physicalMemoryBytes: 64 << 30, processorCount: 12, hasGPU: true),
      memory: FakeMemoryWatch(), clocks: clocks, clock: monotonic, logger: log.logger)
  }
  // It polls for the approval every 2 s while the step holds past `clock_step_settle_seconds`.
  let polls = (ClockGuardSettings.defaults.stepSettleSeconds + 10) / 2
  for _ in 0..<polls {
    try await eventually { monotonic.sleeperCount == 1 }
    fleet.clock.advance(by: 2)
    monotonic.advance(by: .seconds(2))
  }
  // The approval comes while the worker sleeps. Stored during the poll the last step woke, it could be taken by that
  // poll, and the worker, enrolled, would never sleep again.
  try await eventually { monotonic.sleeperCount == 1 }
  let pending = try PendingEnrollment(restoring: try #require(try files.request()))
  let approval = try scene.approve(pending)
  coordinator.enrollment.state.withLock {
    $0.rosters.append(approval.roster.encoded)
    $0.responses[pending.requestID] = approval.response
  }
  fleet.clock.advance(by: 2)
  monotonic.advance(by: .seconds(2))

  let engine = try await value(of: starting)
  #expect(log.entries("enrollment_completed").count == 1)
  #expect(log.entries("enrollment_failed").isEmpty)
  let clockGuard = await engine.environment.clockGuard
  #expect(clockGuard.status.state == .ok)
  #expect(clockGuard.agreement == .unsure)
}
