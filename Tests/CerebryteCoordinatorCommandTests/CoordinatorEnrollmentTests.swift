import CerebryteEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteDeviceEnrollment
@testable import CerebryteSessionServer
@testable import cerebryte_coordinator

// The coordinator enrolling as a node, through the ceremony workers use, its steps answered by its own queue in
// process, and its id pinned in the queue database (docs/spec/enrollment.md, "The coordinator").

/// A coordinator's state directory holding its trust file, and its queue database holding the genesis roster, the
/// authority's prekey and a token opened for the coordinator's identity. One queue at a time is open on it, as one
/// coordinator runs at a time: each test opens it, and a restart opens it again.
private struct CoordinatorEnrolling {
  let fleet: Fleet
  let scene: EnrollmentScene
  let directory: TemporaryDirectory
  let log = CapturedLog()
  let bundle: EnrollmentBundle
  let grant: EnrollmentGrant

  init(trust: Fleet.Trust = .development, grant: EnrollmentGrant = EnrollmentScene.coordinatorGrant())
    async throws
  {
    self.grant = grant
    fleet = try Fleet(trust: trust)
    scene = try EnrollmentScene(fleet: fleet)
    directory = try TemporaryDirectory()
    try fleet.writeTrustFile(in: directory.path)
    let issued = try scene.issue(grant)
    bundle = issued.bundle
    let queue = try await Self.openQueue(in: directory.path, fleet: fleet).queue
    _ = try await queue.publishRoster(fleet.roster.encoded)
    _ = try await queue.publishEnrollmentPrekey(scene.prekeyObject)
    _ = try await queue.openEnrollmentToken(issued.announcement, tokenID: bundle.token.id)
  }

  /// The queue as a start of the coordinator opens it, with the clock guard it judges time by.
  static func openQueue(in directory: String, fleet: Fleet) async throws -> OpenedQueue {
    try await CoordinatorServer.openQueue(
      stateDirectory: directory, clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(),
      alerts: { _ in }, metrics: .forTests(), logger: Logger(label: "test") { _ in SwiftLogNoOpLogHandler() })
  }

  /// The queue a start of the coordinator opens on its state directory.
  func openQueue() async throws -> OpenedQueue { try await Self.openQueue(in: directory.path, fleet: fleet) }

  /// The enrollment a start of the coordinator makes: it knows only what the state directory and the queue hold.
  func enrollment(_ opened: OpenedQueue) -> DeviceEnrollment {
    CoordinatorEnrollment.make(
      stateDirectory: directory.path, queue: opened.queue, clockGuard: opened.clockGuard,
      alerts: AlertSink(metrics: opened.queue.metrics, clock: fleet.clock, logger: log.logger),
      logger: log.logger)
  }

  var files: EnrollmentFiles { EnrollmentFiles(stateDirectory: directory.path) }

  func handOff(_ line: String? = nil, keyStorage: KeyStorage = .software) throws {
    try files.handOff(
      EnrollmentHandoff(
        bundle: line ?? bundle.line, nodeID: grant.id, keyStorage: keyStorage, confirmedAtConsole: false),
      trustMeansEnrolled: false)
  }

  /// The request the coordinator made, as it keeps it.
  func pending() throws -> PendingEnrollment {
    try PendingEnrollment(restoring: try #require(try files.request()))
  }

  /// The operator approves the request with the words the coordinator shows; the authority publishes the roster that
  /// adds it, then stores the response, both at the queue.
  @discardableResult
  func approve(on queue: JobQueue) async throws -> EnrollmentApproval {
    let pending = try pending()
    let approval = try scene.approve(pending, grant: grant)
    _ = try await queue.publishRoster(approval.roster.encoded)
    _ = try await queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
    return approval
  }

  /// The coordinator's enrollment into `trust` rather than the trust its queue loaded.
  func enrollment(_ opened: OpenedQueue, trust: FleetTrust) -> DeviceEnrollment {
    CoordinatorEnrollment.make(
      stateDirectory: directory.path, queue: opened.queue, trust: trust, clockGuard: opened.clockGuard,
      alerts: AlertSink(metrics: opened.queue.metrics, clock: fleet.clock, logger: log.logger),
      logger: log.logger)
  }

  /// Publishes the roster after `roster`, with the coordinator's identity suspended.
  func suspend(after roster: VerifiedRoster, on queue: JobQueue) async throws {
    let next = try fleet.successor(of: roster) { document in
      for index in document.identities.indices where document.identities[index].id == grant.id {
        document.identities[index].status = .suspended
      }
    }
    _ = try await queue.publishRoster(next.encoded)
  }

  /// Steps `enrollment` until it waits or ends, at most `limit` steps.
  @discardableResult
  func settle(_ enrollment: inout DeviceEnrollment, limit: Int = 20) async throws -> EnrollmentProgress {
    for _ in 0..<limit {
      let progress = try await enrollment.advance()
      if progress != .advanced { return progress }
    }
    return .advanced
  }

  var trustFile: Data {
    get throws { try Data(contentsOf: URL(fileURLWithPath: directory.file(FleetTrustFile.name))) }
  }

  /// The names in the state directory, without the database's own files.
  var names: Set<String> {
    get throws {
      Set(
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
          !$0.hasPrefix("coordinator.sqlite") && $0 != "snapshots"
        })
    }
  }

  func reason(of entry: String) -> String? {
    log.entries(entry).last?.metadata["reason"].map { "\($0)" }
  }
}

@Test(.timeLimit(.minutes(1))) func aCoordinatorThatIsNotEnrolledWaitsForABundle() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  #expect(try await enrollment.advance() == .wait)
  #expect(try await enrollment.advance() == .wait)
  #expect(enrolling.log.entries("awaiting_enrollment").count == 1)
  #expect(try enrolling.names == [FleetTrustFile.name])
  #expect(try await queue.coordinatorIdentity() == nil)
}

/// The trust file a coordinator holds before it enrolls does not stop a bundle being handed over to it; for a
/// worker it does, since enrollment writes it.
@Test(.timeLimit(.minutes(1))) func aBundleIsHandedToACoordinatorBesideItsTrustFile() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let handoff = EnrollmentHandoff(
    bundle: enrolling.bundle.line, nodeID: "coordinator-1", keyStorage: .software, confirmedAtConsole: false)
  #expect(throws: EnrollmentFileError.enrolled) { try enrolling.files.handOff(handoff) }
  try enrolling.files.handOff(handoff, trustMeansEnrolled: false)
  #expect(throws: EnrollmentFileError.underWay) {
    try enrolling.files.handOff(handoff, trustMeansEnrolled: false)
  }
}

@Test(.timeLimit(.minutes(1))) func aCoordinatorEnrollsThroughItsOwnQueueAndPinsItsID() async throws {
  for trust in [Fleet.Trust.production, .development] {
    let enrolling = try await CoordinatorEnrolling(trust: trust)
    let opened = try await enrolling.openQueue()
    let queue = opened.queue
    let heldTrust = try enrolling.trustFile
    try enrolling.handOff()
    var enrollment = enrolling.enrollment(opened)
    #expect(try await enrolling.settle(&enrollment) == .wait)
    // The request is made, as a node, and held by the coordinator's own queue.
    let pending = try enrolling.pending()
    #expect(pending.claim.kind == .node)
    #expect(pending.claim.id == "coordinator-1")
    #expect(try await queue.pendingEnrollmentCount() == 1)
    #expect(try await queue.coordinatorIdentity() == nil)

    try await enrolling.approve(on: queue)
    #expect(try await enrolling.settle(&enrollment) == .enrolled)
    let key = try NodeKeyFile.load(at: NodeKeyFile.path(in: enrolling.directory.path))
    let identity = try #require(try await queue.coordinatorIdentity())
    #expect(identity.nodeID == "coordinator-1")
    #expect(identity.publicKey == key.publicKey.rawRepresentation)
    #expect(identity.requestID == pending.requestID)
    #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
    #expect(try enrolling.trustFile == heldTrust)
    // The coordinator's handlers log the request they hold, as for any device.
    #expect(
      enrolling.log.messages.filter { $0.hasPrefix("enrollment_") } == [
        "enrollment_started", "enrollment_clock_offset", "enrollment_request_received",
        "enrollment_fingerprint_ready", "enrollment_completed",
      ])
    #expect(
      enrolling.log.entries("enrollment_completed").first?.metadata == [
        "node_id": "coordinator-1", "request_id": "\(pending.requestID.uuidString.lowercased())",
        "roster_version": "2",
      ])
    // Enrolled: it waits for nothing, and logs nothing more.
    let logged = enrolling.log.all.count
    #expect(try await enrollment.advance() == .enrolled)
    #expect(enrolling.log.all.count == logged)
  }
}

/// The coordinator measures its clock as every device does, against its own refuse limit; answered by its own
/// handlers, it always finds about none.
@Test(.timeLimit(.minutes(1))) func theCoordinatorMeasuresItsClockAgainstItselfAtEnrollment() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let opened = try await enrolling.openQueue()
  try enrolling.handOff()
  var enrollment = enrolling.enrollment(opened)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  let measured = enrolling.log.entries("enrollment_clock_offset").map { entry in
    ["offset_milliseconds", "bound_milliseconds", "limit_milliseconds"].map {
      entry.metadata[$0].map { "\($0)" } ?? "none"
    }
  }
  #expect(measured == [["0", "1", "\(ClockOffsetLimitSettings.defaults.refuseMilliseconds)"]])
  #expect(enrolling.log.entries("enrollment_fingerprint_ready").count == 1)
}

/// Every step on a fresh coordinator start, the queue opened again each time: the enrollment resumes where it was,
/// makes one request and pins once.
@Test(.timeLimit(.minutes(1))) func aRestartAtEachStepResumesTheCoordinatorsEnrollment() async throws {
  let enrolling = try await CoordinatorEnrolling(trust: .production)
  try enrolling.handOff()
  var approved = false
  var progress = EnrollmentProgress.advanced
  for _ in 0..<40 where progress != .enrolled {
    let opened = try await enrolling.openQueue()
    let queue = opened.queue
    var enrollment = enrolling.enrollment(opened)
    progress = try await enrollment.advance()
    if progress == .wait, !approved {
      try await enrolling.approve(on: queue)
      approved = true
    }
  }
  #expect(progress == .enrolled)
  #expect(try await enrolling.openQueue().queue.coordinatorIdentity()?.nodeID == "coordinator-1")
  #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
  #expect(enrolling.log.entries("enrollment_request_received").count == 1)
  #expect(enrolling.log.entries("enrollment_completed").count == 1)
}

/// A restart after the id is pinned, before the enrollment's files are removed, finishes it without pinning again.
@Test(.timeLimit(.minutes(1))) func aRestartAfterThePinFinishesTheEnrollment() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  do {
    let opened = try await enrolling.openQueue()
    let queue = opened.queue
    var enrollment = enrolling.enrollment(opened)
    try await enrolling.settle(&enrollment)
    try await enrolling.approve(on: queue)
    for _ in 0..<10 where try await queue.coordinatorIdentity() == nil {
      #expect(try await enrollment.advance() == .advanced)
    }
  }
  #expect(try enrolling.names.contains(EnrollmentFiles.adoptedName))
  let opened = try await enrolling.openQueue()
  var restarted = enrolling.enrollment(opened)
  #expect(try await enrolling.settle(&restarted) == .enrolled)
  #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
  #expect(enrolling.log.entries("enrollment_completed").count == 1)
}

/// Steps an approved enrollment until it keeps what it adopted, before it pins anything.
private func adopt(_ enrolling: CoordinatorEnrolling, _ enrollment: inout DeviceEnrollment) async throws {
  for _ in 0..<10 where try !enrolling.names.contains(EnrollmentFiles.adoptedName) {
    #expect(try await enrollment.advance() == .advanced)
  }
}

/// The id is pinned only with the key the roster lists for it: a node key file replaced since the request was made
/// stops the step before anything is pinned, and the adoption is kept.
@Test(.timeLimit(.minutes(1))) func aCoordinatorKeyReplacedSinceTheRequestIsNotPinned() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  try await enrolling.approve(on: queue)
  try await adopt(enrolling, &enrollment)
  try enrolling.files.remove(NodeKeyFile.name)
  _ = try NodeKeyFile.create(at: NodeKeyFile.path(in: enrolling.directory.path))
  await #expect(
    throws: DeviceEnrollmentError.adoption("the node key is not the key the roster lists for coordinator-1")
  ) { try await enrollment.advance() }
  #expect(try await queue.coordinatorIdentity() == nil)
  #expect(try enrolling.names.contains(EnrollmentFiles.adoptedName))
}

/// The chain kept is verified again before the pin: one changed since it was kept, here without its genesis roster,
/// though its head still lists the key, stops the step before anything is pinned.
@Test(.timeLimit(.minutes(1))) func anAdoptedChainChangedSinceItWasKeptIsNotPinned() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  try await enrolling.approve(on: queue)
  try await adopt(enrolling, &enrollment)
  let adopted = try #require(try enrolling.files.adopted())
  #expect(adopted.rosters.count == 2)
  try enrolling.files.remove(EnrollmentFiles.adoptedName)
  try enrolling.files.storeAdopted(
    AdoptedEnrollment(
      trust: adopted.trust, nodeID: adopted.nodeID, requestID: adopted.requestID,
      rosters: Array(adopted.rosters.dropFirst())))
  do {
    _ = try await enrollment.advance()
    Issue.record("a chain without its genesis roster was pinned")
  } catch {
    // Refused by the verifier, not by the key check after it: the chain is not one that verifies from the trust.
    guard case .adoption(let reason) = error, !reason.hasPrefix("the node key is not") else {
      Issue.record("expected the chain's verification to stop the step, got \(error)")
      return
    }
  }
  #expect(try await queue.coordinatorIdentity() == nil)
}

/// An identity suspended after the enrollment adopted it, before the pin, is not pinned: the enrollment ends.
@Test(.timeLimit(.minutes(1))) func anIdentitySuspendedBeforeThePinIsNotPinned() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  let approval = try await enrolling.approve(on: queue)
  try await adopt(enrolling, &enrollment)
  try await enrolling.suspend(after: approval.roster, on: queue)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try await expectNothingKept(
    enrolling, on: queue, reason: "identity_not_active", trust: try enrolling.trustFile)
}

/// What each refusal leaves: nothing of the enrollment, the node key included, the trust file as it was, no id
/// pinned, and the coordinator waiting again.
private func expectNothingKept(
  _ enrolling: CoordinatorEnrolling, on queue: JobQueue, reason: String, trust: Data
) async throws {
  #expect(enrolling.reason(of: "enrollment_failed") == reason)
  #expect(try enrolling.names == [FleetTrustFile.name])
  #expect(try enrolling.trustFile == trust)
  #expect(try await queue.coordinatorIdentity() == nil)
  #expect(enrolling.log.messages.suffix(2) == ["enrollment_failed", "awaiting_enrollment"])
}

@Test(.timeLimit(.minutes(1))) func aBundleThatDoesNotPinTheServedKeyEndsTheEnrollment() async throws {
  let enrolling = try await CoordinatorEnrolling()
  var fields = enrolling.bundle.line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
  fields[3] = Data(repeating: 7, count: 32).base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  try enrolling.handOff(fields.joined(separator: ":"))
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try await expectNothingKept(
    enrolling, on: queue, reason: "authority_key_mismatch", trust: try enrolling.trustFile)
  #expect(try await queue.pendingEnrollmentCount() == 0)
}

/// The queue holds a request only while its token's slot is open: one never answered ends once the slot closes.
@Test(.timeLimit(.minutes(1))) func aRequestNeverAnsweredEndsWhenItsTokenCloses() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(try enrolling.names.contains(NodeKeyFile.name))
  enrolling.fleet.clock.advance(by: TimeInterval(DeviceEnrollment.tokenWindow + 1))
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try await expectNothingKept(
    enrolling, on: queue, reason: "request_not_held", trust: try enrolling.trustFile)
}

/// The coordinator's identity in roles bound as `roles`: its own id, a node.
private func coordinatorGrant(roles: [String]) -> EnrollmentGrant {
  EnrollmentGrant(
    kind: .node, id: "coordinator-1", owner: "operator", deviceClass: "mac", labels: [],
    bindings: roles.map { RoleBinding(role: $0, scope: nil, expires: nil) }, capacityCaps: Fleet.defaultCaps,
    supersedes: nil)
}

/// The coordinator pins only an identity that may route and may run no job: a token for any other role, such as the
/// worker's, ends the enrollment, and nothing of it stays.
@Test(.timeLimit(.minutes(1))) func anIdentityOutsideTheCoordinatorsRoleIsNotPinned() async throws {
  for (roles, reason) in [
    (["worker"], "node_route_not_held"), (["coordinator", "worker"], "node_jobs_run_held"),
  ] {
    let enrolling = try await CoordinatorEnrolling(grant: coordinatorGrant(roles: roles))
    try enrolling.handOff()
    let opened = try await enrolling.openQueue()
    let queue = opened.queue
    var enrollment = enrolling.enrollment(opened)
    try await enrolling.settle(&enrollment)
    try await enrolling.approve(on: queue)
    #expect(try await enrolling.settle(&enrollment) == .wait)
    try await expectNothingKept(enrolling, on: queue, reason: reason, trust: try enrolling.trustFile)
    #expect(enrolling.log.entries("enrollment_completed").isEmpty)
  }
}

/// The coordinator enrolls only into the trust its queue loaded at start: an answer under any other is refused, and
/// raised, before anything is pinned.
@Test(.timeLimit(.minutes(1))) func anAdoptionUnderAnotherTrustThanTheQueuesIsRefused() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened, trust: try otherTrust())
  try await enrolling.settle(&enrollment)
  try await enrolling.approve(on: queue)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  try await expectNothingKept(
    enrolling, on: queue, reason: "fleet_trust_mismatch", trust: try enrolling.trustFile)
  #expect(
    enrolling.log.entries("enrollment_response_refused").map { $0.metadata["reason"] } == [
      "fleet_trust_mismatch"
    ])
  #expect(enrolling.log.entries("enrollment_response_refused").map { $0.metadata["alert"] } == ["true"])
  #expect(queue.metrics.value(MetricCatalog.alertsTotal, ["alert": "enrollment_response_refused"]) == 1)
}

/// An adoption kept under the trust the queue loaded is not pinned after a restart under another: refused and
/// raised, rather than tried again.
@Test(.timeLimit(.minutes(1))) func anAdoptionKeptUnderAnotherTrustIsRefusedAfterARestart() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  try await enrolling.approve(on: queue)
  try await adopt(enrolling, &enrollment)
  var restarted = enrolling.enrollment(opened, trust: try otherTrust())
  #expect(try await enrolling.settle(&restarted) == .wait)
  try await expectNothingKept(
    enrolling, on: queue, reason: "fleet_trust_mismatch", trust: try enrolling.trustFile)
  #expect(
    enrolling.log.entries("enrollment_response_refused").map { $0.metadata["reason"] } == [
      "fleet_trust_mismatch"
    ])
}

private func otherTrust() throws -> FleetTrust {
  FleetTrust(
    fleetID: Fleet.fleetID,
    rosters: .insecureDevelopment(developmentKey: try SoftwareCompositeSigningKey().publicKey))
}

/// The trust file on disk is not what the coordinator enrolls into: one changed while it runs neither refuses the
/// answer nor is written, and the coordinator pins its id under the trust its queue loaded.
@Test(.timeLimit(.minutes(1))) func theTrustFileOnDiskIsNotTheTrustTheCoordinatorEnrollsInto() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  try await enrolling.approve(on: queue)
  try FileManager.default.removeItem(atPath: enrolling.directory.file(FleetTrustFile.name))
  try FleetTrustFile.create(
    FleetTrust(
      fleetID: Fleet.fleetID,
      rosters: .insecureDevelopment(developmentKey: try SoftwareCompositeSigningKey().publicKey)),
    in: enrolling.directory.path)
  let changed = try enrolling.trustFile
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  #expect(try await queue.coordinatorIdentity()?.nodeID == "coordinator-1")
  #expect(try enrolling.trustFile == changed)
  #expect(enrolling.log.entries("enrollment_response_refused").isEmpty)
}

/// A node key the enrollment did not make, here one whose pinned id a restored snapshot took back, is neither used
/// nor removed: the enrollment ends before any request is made, and the key stays for the operator.
@Test(.timeLimit(.minutes(1))) func aNodeKeyNoIdIsPinnedForIsKeptAndRefused() async throws {
  for name in [NodeKeyFile.name, HardwareNodeKey.name] {
    let enrolling = try await CoordinatorEnrolling()
    let path = enrolling.directory.file(name)
    try OwnerOnlyPath.writeNew(path, contents: Data("a node key".utf8))
    try enrolling.handOff()
    let opened = try await enrolling.openQueue()
    let queue = opened.queue
    var enrollment = enrolling.enrollment(opened)
    #expect(try await enrolling.settle(&enrollment) == .wait)
    #expect(enrolling.reason(of: "enrollment_failed") == "node_key_not_pinned")
    #expect(try enrolling.names == [FleetTrustFile.name, name])
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("a node key".utf8))
    #expect(try await queue.pendingEnrollmentCount() == 0)
    #expect(try await queue.coordinatorIdentity() == nil)
  }
}

/// A bundle handed to a coordinator enrolled already is refused, and its key and id stay as they are.
@Test(.timeLimit(.minutes(1))) func aBundleForACoordinatorEnrolledAlreadyIsRefused() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  try await enrolling.approve(on: queue)
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  let identity = try await queue.coordinatorIdentity()
  let key = try Data(contentsOf: URL(fileURLWithPath: enrolling.directory.file(NodeKeyFile.name)))

  let another = try enrolling.scene.issue(EnrollmentScene.coordinatorGrant(id: "coordinator-2")).bundle
  try enrolling.files.handOff(
    EnrollmentHandoff(
      bundle: another.line, nodeID: "coordinator-2", keyStorage: .software, confirmedAtConsole: false),
    trustMeansEnrolled: false)
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  #expect(enrolling.reason(of: "enrollment_failed") == "already_enrolled")
  #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
  #expect(try Data(contentsOf: URL(fileURLWithPath: enrolling.directory.file(NodeKeyFile.name))) == key)
  #expect(try await queue.coordinatorIdentity() == identity)
}

// MARK: - The identity at start

@Test(.timeLimit(.minutes(1))) func theStartLogsTheIdentityTheCoordinatorEnrolledAs() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  let check = CapturedLog()
  await CoordinatorIdentityCheck.log(
    stateDirectory: enrolling.directory.path, queue: queue, logger: check.logger)
  #expect(check.all.isEmpty)

  try enrolling.handOff()
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  let approval = try await enrolling.approve(on: queue)
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  await CoordinatorIdentityCheck.log(
    stateDirectory: enrolling.directory.path, queue: queue, logger: check.logger)
  let logged = try #require(check.entries("coordinator_identity").first)
  #expect(logged.level == .info)
  #expect(logged.metadata == ["node_id": "coordinator-1", "key_storage": "software"])

  // Suspended since: reported as not current, a warning, and the coordinator serves on.
  try await enrolling.suspend(after: approval.roster, on: queue)
  await CoordinatorIdentityCheck.log(
    stateDirectory: enrolling.directory.path, queue: queue, logger: check.logger)
  let warned = try #require(check.entries("coordinator_identity_not_current").first)
  #expect(warned.level == .warning)
  #expect(warned.metadata == ["node_id": "coordinator-1", "reason": "identity_not_active"])
  #expect(check.entries("coordinator_identity").count == 1)
}

/// The storage reported is the one the node key is loaded from: a hardware key file is there even as a link that
/// leads nowhere, which the key's load refuses rather than taking `node-key`.
@Test(.timeLimit(.minutes(1))) func theKeyStorageIsTheOneTheNodeKeyIsLoadedFrom() async throws {
  let enrolling = try await CoordinatorEnrolling()
  #expect(try NodeKey.storage(in: enrolling.directory.path) == .software)
  try FileManager.default.createSymbolicLink(
    atPath: enrolling.directory.file(HardwareNodeKey.name),
    withDestinationPath: enrolling.directory.file("gone"))
  #expect(try NodeKey.storage(in: enrolling.directory.path) == .hardware)
}

/// A key file that is not the key pinned, or none, is reported; the coordinator still serves.
@Test(.timeLimit(.minutes(1))) func aKeyOtherThanThePinnedOneIsReportedUnusable() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  _ = try await queue.pinCoordinatorIdentity(
    nodeID: Fleet.mac, publicKey: enrolling.fleet.key(Fleet.mac).publicKey, requestID: UUID())
  await CoordinatorIdentityCheck.log(
    stateDirectory: enrolling.directory.path, queue: queue, logger: enrolling.log.logger)
  _ = try NodeKeyFile.create(at: NodeKeyFile.path(in: enrolling.directory.path))
  await CoordinatorIdentityCheck.log(
    stateDirectory: enrolling.directory.path, queue: queue, logger: enrolling.log.logger)
  let reported = enrolling.log.entries("coordinator_key_unusable")
  #expect(reported.map(\.level) == [.error, .error])
  #expect(reported.map { $0.metadata["reason"] } == ["key_missing", "key_not_pinned"])
  #expect(reported.allSatisfy { $0.metadata["node_id"] == "\(Fleet.mac)" })
  #expect(enrolling.log.entries("coordinator_identity").isEmpty)
}

/// A key that could not be loaded at start for a reason that passes is reported as a warning with its cause, not as
/// unusable: the first session loads it again. A definite failure is still reported unusable.
@Test(.timeLimit(.minutes(1))) func aKeyNotLoadedAtStartForAReasonThatPassesIsAWarning() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let queue = try await enrolling.openQueue().queue
  _ = try await queue.pinCoordinatorIdentity(
    nodeID: Fleet.mac, publicKey: enrolling.fleet.key(Fleet.mac).publicKey, requestID: UUID())
  let failures: [NodeIdentityError] = [
    .keyFile(.io(errno: EMFILE)), .hardwareKeyStorage(.io(path: "/state/node-hardware-key", errno: EIO)),
    .keyFile(.malformed),
  ]
  for failure in failures {
    await CoordinatorIdentityCheck.log(queue: queue, logger: enrolling.log.logger) {
      () throws(NodeIdentityError) in throw failure
    }
  }
  let warned = enrolling.log.entries("coordinator_key_load_failed")
  #expect(warned.map(\.level) == [.warning, .warning])
  #expect(
    warned.map(\.metadata) == [
      [
        "node_id": "\(Fleet.mac)", "reason": "transient", "cause": "EMFILE", "suppressed": "0",
        "failures": "1",
      ],
      ["node_id": "\(Fleet.mac)", "reason": "transient", "cause": "EIO", "suppressed": "0", "failures": "1"],
    ])
  let reported = enrolling.log.entries("coordinator_key_unusable")
  #expect(reported.map(\.level) == [.error])
  #expect(reported.map { $0.metadata["reason"] } == ["\(NodeIdentityError.keyFile(.malformed))"])
  #expect(enrolling.log.entries("coordinator_identity").isEmpty)
}

// MARK: - The key sessions are answered with

/// A key directory as `serve` loads its key from for sessions, with `NodeKey.load(in:)`.
enum ServeKeyDirectory: CaseIterable {
  case malformed, missing, unsearchable

  /// What a definite failure of this directory is logged with.
  var cause: String {
    switch self {
    case .malformed: "malformed"
    case .missing: "ENOENT"
    case .unsearchable: "EACCES"
    }
  }

  func make(in directory: String) throws {
    switch self {
    case .malformed:
      let malformed = Data("cerebryte-node-key-v1\n".utf8) + Data(repeating: 7, count: 32)
      guard
        FileManager.default.createFile(
          atPath: NodeKeyFile.path(in: directory), contents: malformed, attributes: [.posixPermissions: 0o600]
        )
      else { throw CocoaError(.fileWriteUnknown) }
    case .missing: break
    case .unsearchable: guard chmod(directory, 0o600) == 0 else { throw POSIXError(.EPERM) }
    }
  }
}

/// The responder over the enrolled queue, pinned as `Fleet.mac`, loading its key as `serve` does from `directory`.
private func responder(
  _ enrolling: CoordinatorEnrolling, keysIn directory: String
) async throws -> (ResponderIdentity, OpenedQueue) {
  let opened = try await enrolling.openQueue()
  _ = try await opened.queue.pinCoordinatorIdentity(
    nodeID: Fleet.mac, publicKey: enrolling.fleet.key(Fleet.mac).publicKey, requestID: UUID())
  let responder = ResponderIdentity(
    queue: opened.queue, loadKey: { _ in try NodeKey.load(in: directory) }, clock: opened.clockGuard.clock,
    logger: enrolling.log.logger, failureLogWindow: SessionSettings().refusalAlertWindowSeconds)
  return (responder, opened)
}

/// The key `serve` loads for sessions answers as the pinned identity.
@Test(.timeLimit(.minutes(1))) func theNodeKeyServeLoadsAnswersSessionsAsThePin() async throws {
  let enrolling = try await CoordinatorEnrolling()
  let keys = try TemporaryDirectory()
  try enrolling.fleet.key(Fleet.mac).writeAsNodeKey(in: keys.path)
  let (responder, _) = try await responder(enrolling, keysIn: keys.path)
  #expect(try await responder.current().id == Fleet.mac)
  #expect(enrolling.log.entries("coordinator_key_load_failed").isEmpty)
}

/// A node key `serve` cannot load for a definite reason stays unusable, even once the right key is in place.
@Test(.timeLimit(.minutes(1)), arguments: ServeKeyDirectory.allCases)
func aNodeKeyServeCannotLoadForADefiniteReasonStaysUnusable(_ case: ServeKeyDirectory) async throws {
  let enrolling = try await CoordinatorEnrolling()
  let keys = try TemporaryDirectory()
  defer { withExtendedLifetime(keys) { _ = chmod(keys.path, 0o700) } }
  try `case`.make(in: keys.path)
  let (responder, opened) = try await responder(enrolling, keysIn: keys.path)
  let unusable = SessionUnavailable(reason: "key_unusable")
  await #expect(throws: unusable) { try await responder.current() }
  #expect(chmod(keys.path, 0o700) == 0)
  try? FileManager.default.removeItem(atPath: NodeKeyFile.path(in: keys.path))
  try enrolling.fleet.key(Fleet.mac).writeAsNodeKey(in: keys.path)
  enrolling.fleet.clock.advance(by: 60)
  await #expect(throws: unusable) { try await responder.current() }
  #expect(
    enrolling.log.entries("coordinator_key_load_failed").map(\.metadata) == [
      [
        "node_id": "\(Fleet.mac)", "reason": "definite", "cause": "\(`case`.cause)", "suppressed": "0",
        "failures": "1",
      ]
    ])
  #expect(
    opened.queue.metrics.series(MetricCatalog.coordinatorKeyLoadFailuresTotal) == [["reason": "definite"]: 1])
}

// MARK: - The service

/// The coordinator's pin, failing as a database that cannot be read until the test lets it be.
private final class FailingPin: EnrollmentPin, Sendable {
  let pin: CoordinatorPin
  let failing = Mutex(true)

  init(_ pin: CoordinatorPin) { self.pin = pin }

  func isPinned() async throws(DeviceEnrollmentError) -> Bool {
    if failing.withLock({ $0 }) { throw .identity(.storage("store_unavailable")) }
    return try await pin.isPinned()
  }

  func heldTrust() -> FleetTrust? { pin.heldTrust() }

  func pin(_ adopted: AdoptedEnrollment, key: any CompositeSigningKey, under trust: FleetTrust)
    async throws(EnrollmentStop)
  {
    try await pin.pin(adopted, key: key, under: trust)
  }
}

/// A local failure pauses the steps, logged, and they resume after the pause: the coordinator goes on serving.
@Test(.timeLimit(.minutes(1))) func theEnrollmentServicePausesOnALocalFailureAndResumes() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff()
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  let logger = enrolling.log.logger
  let pin = FailingPin(
    CoordinatorPin(queue: queue, trust: queue.fleetTrust, wallClock: enrolling.fleet.clock, logger: logger))
  let enrollment = DeviceEnrollment(
    stateDirectory: enrolling.directory.path, pin: pin,
    transport: InProcessEnrollmentTransport(
      api: CoordinatorAPI(queue: queue, clockGuard: opened.clockGuard, logger: logger), logger: logger),
    wallClock: opened.clockGuard.clock, signingClock: opened.clockGuard.rawClock,
    clockCheck: EnrollmentClockCheck(limitMilliseconds: 5_000, elapsed: { opened.clockGuard.elapsed }),
    alertResponseRefused: { _, _ in }, logger: logger)
  let sleeper = ManualSleepClock()
  let service = EnrollmentService(enrollment: enrollment, sleeper: sleeper, logger: logger)
  let running = Task { await service.run() }
  defer { running.cancel() }
  try await eventually { enrolling.log.entries("enrollment_paused").count == 1 && sleeper.sleeperCount == 1 }
  #expect(enrolling.log.entries("enrollment_paused").first?.level == .error)
  #expect(try enrolling.names.contains(EnrollmentFiles.handoffName))
  pin.failing.withLock { $0 = false }
  sleeper.advance(by: EnrollmentService<ManualSleepClock>.pauseAfterFailure)
  try await eventually { enrolling.log.entries("enrollment_fingerprint_ready").count == 1 }
  try await eventually { sleeper.sleeperCount == 1 }
  #expect(enrolling.log.entries("enrollment_paused").count == 1)
  running.cancel()
  await running.value
}

// MARK: - Hardware

extension Tag {
  /// Needs this Mac's Secure Enclave. Opt in with `CEREBRYTE_HARDWARE_TESTS=1`; never run in CI.
  @Tag static var hardware: Self
}

private let hardwareTestsEnabled =
  ProcessInfo.processInfo.environment["CEREBRYTE_HARDWARE_TESTS"] == "1" && HardwareNodeKey.isAvailable

/// The service makes the coordinator's key in the Secure Enclave, the roster lists it, and the key it loads at start
/// is the one pinned and signs.
@Test(.timeLimit(.minutes(1)), .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func theCoordinatorsHardwareKeyIsMadeByTheServiceAndPinned() async throws {
  let enrolling = try await CoordinatorEnrolling()
  try enrolling.handOff(keyStorage: .hardware)
  let opened = try await enrolling.openQueue()
  let queue = opened.queue
  var enrollment = enrolling.enrollment(opened)
  try await enrolling.settle(&enrollment)
  #expect(
    try enrolling.pending().claim.identityKey.protection == KeyProtection(mldsa: .hardware, ecdsa: .hardware))
  try await enrolling.approve(on: queue)
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  #expect(try enrolling.names == [FleetTrustFile.name, HardwareNodeKey.name])
  let key = try NodeKey.load(in: enrolling.directory.path)
  #expect(try await queue.coordinatorIdentity()?.publicKey == key.publicKey.rawRepresentation)
  let message = Data("cerebryte.test.message".utf8)
  let context = Data("cerebryte.test.context".utf8)
  try key.publicKey.verify(try key.signature(for: message, context: context), for: message, context: context)
  await CoordinatorIdentityCheck.log(
    stateDirectory: enrolling.directory.path, queue: queue, logger: enrolling.log.logger)
  #expect(enrolling.log.entries("coordinator_identity").first?.metadata["key_storage"] == "hardware")
}
