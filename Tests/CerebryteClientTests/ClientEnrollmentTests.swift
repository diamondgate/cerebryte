import CerebryteEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteClient
@testable import CerebryteDeviceEnrollment

extension Tag {
  /// Needs this Mac's Secure Enclave. Opt in with `CEREBRYTE_HARDWARE_TESTS=1`; never run in CI.
  @Tag static var hardware: Self
}

/// Hardware tests run only when asked for, on a Mac with a Secure Enclave. Their keys have no access condition, so
/// no prompt appears, and are kept only as blobs in a temporary directory.
private let hardwareTestsEnabled =
  ProcessInfo.processInfo.environment["CEREBRYTE_HARDWARE_TESTS"] == "1" && HardwareNodeKey.isAvailable

// An operator device enrolling as a client through the ceremony: the steps a node takes, claiming an
// `operator-device`, against the fleet's development authority, with the id pinned in `client.sqlite`.

/// The coordinator's enrollment operations and directory, in memory.
private final class EnrollmentCoordinator: EnrollmentTransport {
  struct State {
    var authority: (key: Data, prekey: Data)?
    var envelopes: [Data] = []
    var responses: [UUID: Data] = [:]
    var rosters: [Data] = []
    /// The clock the authority's answer is timed by, this far ahead of it, in milliseconds, and the client's
    /// monotonic clock, moved on by how long the answer takes to come back.
    var clock: ManualClock?
    var clockAheadMilliseconds: Int64 = 0
    var monotonic: ManualSleepClock?
    var answerTakes: Duration = .zero
  }

  let state = Mutex(State())

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    state.withLock { state in
      switch call {
      case .authority:
        guard let authority = state.authority else {
          return .refused(CoordinatorProblem(status: 404, reason: "not_found"))
        }
        let received = state.clock.map { wholeMilliseconds($0.now()) + state.clockAheadMilliseconds }
        state.monotonic?.advance(by: state.answerTakes)
        return .authority(
          identityKey: authority.key, prekey: authority.prekey,
          clock: received.map { CoordinatorTimes(receivedAt: $0, repliedAt: $0) })
      case .request(let envelope):
        state.envelopes.append(envelope)
        return .received
      case .response(let requestID):
        if let response = state.responses[requestID] { return .response(response) }
        return .waiting
      case .directory(let request):
        let after = (try? SignedObject(parsing: request).header.rosterVersion) ?? 0
        let newer = state.rosters.filter { rosterVersion(of: $0) > after }
        return .rosters(
          DeliveredRosters(
            rosters: newer, rosterVersion: state.rosters.last.map(rosterVersion) ?? 0, checkpoint: nil))
      }
    }
  }
}

private func rosterVersion(of roster: Data) -> UInt64 {
  guard let object = try? SignedObject(parsing: roster) else { return 0 }
  return (try? StrictJSONBody.decode(RosterDocument.self, from: object.body))?.version ?? 0
}

/// An operator device's grant, `laptop-5`, bound to the operator-submit role, held to the `routine` tier unless
/// `scoped` is false.
private func operatorDeviceGrant(scoped: Bool = true) -> EnrollmentGrant {
  EnrollmentGrant(
    kind: .operatorDevice, id: "laptop-5", owner: "operator", deviceClass: "laptop",
    bindings: [
      RoleBinding(role: "operator-submit", scope: scoped ? GrantScope(tiers: ["routine"]) : nil, expires: nil)
    ])
}

/// A client state directory with nothing in it yet, and a coordinator serving the authority's prekey and the genesis
/// roster.
private struct Enrolling {
  let fleet: Fleet
  let scene: EnrollmentScene
  let directory: TemporaryDirectory
  let database: Database
  let coordinator = EnrollmentCoordinator()
  let log = CapturedLog()
  let bundle: EnrollmentBundle
  let grant: EnrollmentGrant
  /// The client's monotonic clock, which the read of the authority is timed on.
  let monotonic = ManualSleepClock()

  init(grant: EnrollmentGrant = operatorDeviceGrant()) throws {
    self.grant = grant
    fleet = try Fleet(trust: .development)
    scene = try EnrollmentScene(fleet: fleet)
    directory = try TemporaryDirectory()
    database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    bundle = try scene.issue(grant).bundle
    let served = (key: scene.authorityKey.rawRepresentation, prekey: scene.prekeyObject)
    let genesis = fleet.roster.encoded
    let clock = fleet.clock
    let monotonic = monotonic
    coordinator.state.withLock {
      $0.authority = served
      $0.rosters = [genesis]
      $0.clock = clock
      $0.monotonic = monotonic
    }
  }

  func enrollment(
    coordinatorAddress: String = CoordinatorAddress.standard,
    clockOffsetLimitMilliseconds: Int64 = ClientEnrollment.defaultClockOffsetLimitMilliseconds
  ) throws -> ClientEnrollment {
    ClientEnrollment(
      stateDirectory: directory.path, database: database, transport: coordinator,
      coordinatorAddress: try CoordinatorAddress(coordinatorAddress), wallClock: fleet.clock,
      monotonic: monotonic, clockOffsetLimitMilliseconds: clockOffsetLimitMilliseconds, logger: log.logger)
  }

  func handOff(_ keyStorage: KeyStorage, atConsole: Bool) throws {
    try ClientEnrollment.handOff(
      bundle: bundle.line, id: grant.id, keyStorage: keyStorage, confirmedAtConsole: atConsole,
      in: directory.path)
  }

  /// The request the device made, as the authority receives it.
  func received() throws -> PendingApproval {
    let envelope = try #require(coordinator.state.withLock { $0.envelopes.last })
    return try scene.authority.receive(envelope, chain: [fleet.roster])
  }

  /// The operator approves the request with the words the device shows; the authority publishes the roster, then
  /// the response.
  func approve(_ pending: PendingApproval) throws {
    let saved = try #require(try EnrollmentFiles(stateDirectory: directory.path).request())
    let device = try PendingEnrollment(restoring: saved)
    let approval = try scene.authority.approve(
      pending.requestID, typedWords: device.fingerprint.typedWords.joined(separator: " "), grant: grant,
      chain: [fleet.roster])
    let roster = approval.roster.encoded
    let response = approval.response
    coordinator.state.withLock {
      $0.rosters.append(roster)
      $0.responses[pending.requestID] = response
    }
  }

  /// Steps `enrollment` until it waits or ends, at most `limit` steps.
  @discardableResult
  func settle(_ enrollment: inout ClientEnrollment, limit: Int = 20) async throws -> EnrollmentProgress {
    for _ in 0..<limit {
      let progress = try await enrollment.advance()
      if progress != .advanced { return progress }
    }
    return .advanced
  }

  /// The client as it starts once enrolled: its identity and roster, from the state directory alone.
  func client() throws -> (identity: SessionIdentity, roster: ClientRoster) {
    let identity = try ClientIdentity.load(stateDirectory: directory.path, database: database)
    let roster = try ClientRoster(
      stateDirectory: directory.path, database: database, identity: identity, clock: fleet.clock,
      logger: log.logger)
    return (identity, roster)
  }
}

/// Enrolls `enrolling` with its key held as `keyStorage`, approved as its token grants; answers what the authority
/// saw of the request.
private func enroll(
  _ enrolling: Enrolling, keyStorage: KeyStorage, atConsole: Bool
) async throws -> PendingApproval {
  try enrolling.handOff(keyStorage, atConsole: atConsole)
  var enrollment = try enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  let received = try enrolling.received()
  try enrolling.approve(received)
  #expect(try await enrolling.settle(&enrollment) == .enrolled)
  return received
}

/// With a software key, confirmed remotely, the device claims an `operator-device` with its key recorded as
/// software, so the ceiling applies: a binding held to the `routine` tier is within it, and the device enrolls. Its
/// id, key and chain are pinned in `client.sqlite`, the trust file is written, and the client starts from them.
@Test(.timeLimit(.minutes(1))) func anOperatorDeviceWithASoftwareKeyEnrollsUnderTheCeiling() async throws {
  let enrolling = try Enrolling()
  let received = try await enroll(enrolling, keyStorage: .software, atConsole: false)
  #expect(received.claim.kind == .operatorDevice)
  #expect(received.claim.id == "laptop-5")
  #expect(received.claim.identityKey.protection == KeyProtection(mldsa: .software, ecdsa: .software))
  #expect(received.claim.presenceKey == nil)
  #expect(received.claim.confirmation == .remote)
  #expect(received.ceilingApplies)

  let pinned = try #require(try ClientIdentity.pinned(in: enrolling.database))
  #expect(pinned.id == "laptop-5")
  let client = try enrolling.client()
  #expect(client.identity.id == "laptop-5")
  #expect(client.identity.key.publicKey.rawRepresentation == pinned.publicKey)
  #expect(client.roster.held.head.rosterVersion == 2)
  let entry = try #require(client.roster.held.head.document.identities.first { $0.id == "laptop-5" })
  #expect(entry.kind == .operatorDevice)
  #expect(entry.identityKey.protection == KeyProtection(mldsa: .software, ecdsa: .software))
  #expect(entry.presenceKey == nil)
  #expect(try NodeKey.storage(in: enrolling.directory.path) == .software)
  #expect(enrolling.log.entries("enrollment_completed").count == 1)
  #expect(
    enrolling.log.entries("roster_adopted").map { $0.metadata["source"] } == ["enrollment", "enrollment"])
  #expect(
    try Set(FileManager.default.contentsOfDirectory(atPath: enrolling.directory.path)).subtracting([
      "client.sqlite", "client.sqlite-shm", "client.sqlite-wal", "snapshots",
    ]) == [FleetTrustFile.name, NodeKeyFile.name])
}

/// The client keeps the coordinator address it reaches, owner-only, with its request, which `enroll` resumed sends
/// to again; the files the enrollment leaves once enrolled hold no address (above).
@Test(.timeLimit(.minutes(1))) func aClientKeepsTheCoordinatorAddressWithItsRequest() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff(.software, atConsole: false)
  var enrollment = try enrolling.enrollment(coordinatorAddress: "http://[2001:db8::10]:7600")
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
  let files = EnrollmentFiles(stateDirectory: enrolling.directory.path)
  #expect(try files.coordinatorAddress() == "http://[2001:db8::10]:7600")
  let kept = enrolling.directory.file(EnrollmentFiles.coordinatorName)
  #expect(try enrolling.directory.mode(of: kept) == 0o600)
}

/// An address kept before a restart that came before the request was kept is replaced by the one the request
/// is then sent to.
@Test(.timeLimit(.minutes(1))) func anAddressKeptBeforeTheRequestIsReplacedByTheOneItIsSentTo() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff(.software, atConsole: false)
  try OwnerOnlyPath.writeNew(
    enrolling.directory.file(EnrollmentFiles.coordinatorName),
    contents: Data(#"{"coordinator":"http://192.0.2.99:1","request_id":"\#(UUID().uuidString)"}"#.utf8))
  var enrollment = try enrolling.enrollment(coordinatorAddress: "http://192.0.2.10:23732")
  #expect(try await enrolling.settle(&enrollment) == .wait)
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
  let files = EnrollmentFiles(stateDirectory: enrolling.directory.path)
  #expect(try files.coordinatorAddress() == "http://192.0.2.10:23732")
}

/// The address is kept before the request: a step that cannot keep the address keeps no request, and sends
/// nothing.
@Test(.timeLimit(.minutes(1))) func theAddressIsKeptBeforeTheRequest() async throws {
  let enrolling = try Enrolling()
  try enrolling.handOff(.software, atConsole: false)
  #expect(mkdir(enrolling.directory.file(EnrollmentFiles.coordinatorName), 0o700) == 0)
  var enrollment = try enrolling.enrollment(coordinatorAddress: "http://192.0.2.10:23732")
  await #expect(throws: DeviceEnrollmentError.self) { try await enrolling.settle(&enrollment) }
  #expect(try EnrollmentFiles(stateDirectory: enrolling.directory.path).request() == nil)
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
}

/// One read of the authority as a test sets it: the coordinator `ahead` milliseconds ahead, its answer `takes`
/// seconds in coming, and what the client measures of it, against its limit of `limit` milliseconds.
struct ClientClockCase: Sendable, CustomTestStringConvertible {
  let ahead: Int64
  let takes: Int64
  let limit: Int64
  let offset: Int64
  let bound: Int64
  let sends: Bool

  var testDescription: String { "\(ahead) ms ahead, \(takes) s, limit \(limit) ms" }
}

/// A client measures its clock against the coordinator's as it reads the authority, and stops there, before it makes
/// a key or sends anything, when it is certainly further off than its limit: the token's slot stays open. A midpoint
/// past the limit stops nothing while the offset may still be within it; at either edge, the coordinator 2001 ms
/// ahead or behind, the offset is certainly beyond 2000 ms, and 1 ms short of it, not.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ClientClockCase(ahead: 1_500, takes: 0, limit: 2_000, offset: 1_500, bound: 1, sends: true),
    ClientClockCase(ahead: 2_500, takes: 0, limit: 2_000, offset: 2_500, bound: 1, sends: false),
    ClientClockCase(ahead: 8_000, takes: 4, limit: 5_000, offset: 6_000, bound: 2_001, sends: true),
    ClientClockCase(ahead: 2_001, takes: 0, limit: 2_000, offset: 2_001, bound: 1, sends: false),
    ClientClockCase(ahead: -2_001, takes: 0, limit: 2_000, offset: -2_001, bound: 1, sends: false),
    ClientClockCase(ahead: 2_000, takes: 0, limit: 2_000, offset: 2_000, bound: 1, sends: true),
    ClientClockCase(ahead: -2_000, takes: 0, limit: 2_000, offset: -2_000, bound: 1, sends: true),
  ])
func aClientEnrollsOnlyWithinItsClockOffsetLimit(_ read: ClientClockCase) async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock {
    $0.clockAheadMilliseconds = read.ahead
    $0.answerTakes = .seconds(read.takes)
  }
  let sends = read.sends
  try enrolling.handOff(.software, atConsole: false)
  var enrollment = try enrolling.enrollment(clockOffsetLimitMilliseconds: read.limit)
  #expect(try await enrolling.settle(&enrollment) == .wait)
  let measured = enrolling.log.entries("enrollment_clock_offset").map { entry in
    ["offset_milliseconds", "bound_milliseconds", "limit_milliseconds"].map {
      entry.metadata[$0].map { "\($0)" } ?? "none"
    }
  }
  #expect(measured == [["\(read.offset)", "\(read.bound)", "\(read.limit)"]])
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == (sends ? 1 : 0))
  let failed = enrolling.log.entries("enrollment_failed").map { $0.metadata["reason"].map { "\($0)" } }
  #expect(failed == (sends ? [] : ["clock_offset_exceeded"]))
  #expect(FileManager.default.fileExists(atPath: enrolling.directory.file(NodeKeyFile.name)) == sends)
}

/// A software key holds even a device confirmed at its own console to the ceiling: an operator-submit binding not
/// held to the lowest tier is refused.
@Test(.timeLimit(.minutes(1))) func aSoftwareKeyHoldsAnOperatorDeviceToTheCeiling() async throws {
  let enrolling = try Enrolling(grant: operatorDeviceGrant(scoped: false))
  try enrolling.handOff(.software, atConsole: true)
  var enrollment = try enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  let received = try enrolling.received()
  #expect(received.claim.confirmation == .localConsole)
  #expect(received.ceilingApplies)
  #expect(throws: EnrollmentAuthorityError.ceilingExceeded) { try enrolling.approve(received) }
  #expect(try ClientIdentity.pinned(in: enrolling.database) == nil)
}

/// A client claims an `operator-device` whatever the token: a node's token is refused for it.
@Test(.timeLimit(.minutes(1))) func aClientDoesNotEnrollUnderANodesToken() async throws {
  let enrolling = try Enrolling(grant: EnrollmentScene.nodeGrant(id: "laptop-5"))
  try enrolling.handOff(.software, atConsole: false)
  var enrollment = try enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  let refusal = #expect(throws: EnrollmentAuthorityError.self) { try enrolling.received() }
  #expect(refusal?.reason == "grant_mismatch")
}

/// A client already enrolled refuses another bundle before it makes any key.
@Test(.timeLimit(.minutes(1))) func anEnrolledClientRefusesAnotherBundle() async throws {
  let enrolling = try Enrolling()
  _ = try await enroll(enrolling, keyStorage: .software, atConsole: false)
  #expect(throws: EnrollmentFileError.enrolled) { try enrolling.handOff(.software, atConsole: false) }
}

/// In the Secure Enclave, the default, and confirmed at its console, the device is not held to the ceiling: the
/// unscoped operator-submit binding is approved. The key is used again from its file once enrolled: it signs a
/// directory request that verifies under the key the roster lists.
@Test(.timeLimit(.minutes(1)), .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func anOperatorDeviceWithAHardwareKeyEnrollsAtItsConsoleAboveTheCeiling() async throws {
  let enrolling = try Enrolling(grant: operatorDeviceGrant(scoped: false))
  try ClientEnrollment.handOff(
    bundle: enrolling.bundle.line, id: "laptop-5", confirmedAtConsole: true, in: enrolling.directory.path)
  var enrollment = try enrolling.enrollment()
  #expect(try await enrolling.settle(&enrollment) == .wait)
  let received = try enrolling.received()
  #expect(received.claim.identityKey.protection == KeyProtection(mldsa: .hardware, ecdsa: .hardware))
  #expect(!received.ceilingApplies)
  try enrolling.approve(received)
  #expect(try await enrolling.settle(&enrollment) == .enrolled)

  #expect(try NodeKey.storage(in: enrolling.directory.path) == .hardware)
  let client = try enrolling.client()
  let entry = try #require(client.roster.held.head.document.identities.first { $0.id == "laptop-5" })
  #expect(entry.identityKey.protection == KeyProtection(mldsa: .hardware, ecdsa: .hardware))
  let request = try RosterKeySigner(
    id: client.identity.id, key: client.identity.key, fleetID: Fleet.fleetID, clock: enrolling.fleet.clock
  ).sign(
    .directoryRequest, body: DirectoryRequestBody(), rosterVersion: 2, epoch: 1,
    lifetime: ClientRoster.directoryRequestLifetime, audience: JobObjects.audience(for: .directoryRequest))
  let listed = try CompositePublicKey(rawRepresentation: entry.identityKey.publicKey)
  try listed.verifyIdentitySignature(of: request)
}
