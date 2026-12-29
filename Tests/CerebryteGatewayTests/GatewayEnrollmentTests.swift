import CerebryteEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
@_spi(Testing) import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteDeviceEnrollment
@testable import CerebryteGateway

// A gateway's enrollment as a node: a worker's steps, pinning only an identity that may serve the model service and
// nothing else, under development trust only.

/// A coordinator in memory, as far as an enrollment reaches it: the authority's prekey, the request, the response and
/// the directory.
private final class EnrollmentCoordinator: EnrollmentTransport {
  struct State {
    var authority: (key: Data, prekey: Data)?
    var envelopes: [Data] = []
    var responses: [UUID: Data] = [:]
    var rosters: [Data] = []
  }

  let state = Mutex(State())

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    state.withLock { state in
      switch call {
      case .authority:
        guard let authority = state.authority else {
          return .refused(CoordinatorProblem(status: 404, reason: "not_found"))
        }
        return .authority(identityKey: authority.key, prekey: authority.prekey, clock: nil)
      case .request(let envelope):
        state.envelopes.append(envelope)
        return .received
      case .response(let requestID):
        return state.responses[requestID].map { .response($0) } ?? .waiting
      case .directory(let request):
        let after = (try? SignedObject(parsing: request).header.rosterVersion) ?? 0
        let versions = state.rosters.map {
          (try? StrictJSONBody.decode(RosterDocument.self, from: SignedObject(parsing: $0).body))?.version
            ?? 0
        }
        return .rosters(
          DeliveredRosters(
            rosters: zip(state.rosters, versions).filter { $0.1 > after }.map(\.0),
            rosterVersion: versions.last ?? 0, checkpoint: nil))
      }
    }
  }
}

/// A gateway's state directory with nothing in it yet, the fleet's authority, a token for `bindings`, and a coordinator
/// serving the authority's prekey and the chain the token was issued under: versions 1 and 2, which defines the
/// `model-gateway` role.
private struct Enrolling {
  static let nodeID = "gateway-10"

  let scene: GatewayScene
  let authority: EnrollmentScene
  let grant: EnrollmentGrant
  let chain: [VerifiedRoster]
  let directory: TemporaryDirectory
  let database: Database
  let clockGuard: ClockGuard
  let coordinator = EnrollmentCoordinator()
  let bundle: EnrollmentBundle

  init(trust: Fleet.Trust = .development, nodeID: String = nodeID, roles: [String] = ["model-gateway"]) throws
  {
    scene = try GatewayScene(trust: trust)
    authority = try EnrollmentScene(fleet: scene.fleet)
    chain = [scene.fleet.roster, scene.roster]
    grant = EnrollmentGrant(
      kind: .node, id: nodeID, owner: "operator", deviceClass: "mac", labels: [],
      bindings: roles.map { GatewayScene.binding($0) }, capacityCaps: Fleet.defaultCaps, supersedes: nil)
    bundle = try authority.issue(grant, chain: chain).bundle
    directory = try TemporaryDirectory()
    database = try StateDatabase.open(GatewayDatabase.kind, in: directory.path, at: scene.clock.unixSeconds)
    clockGuard = try scene.clocks.clockGuard(on: database)
    let served = (key: authority.authorityKey.rawRepresentation, prekey: authority.prekeyObject)
    let rosters = chain.map(\.encoded)
    coordinator.state.withLock {
      $0.authority = served
      $0.rosters = rosters
    }
    try EnrollmentFiles(stateDirectory: directory.path).handOff(
      EnrollmentHandoff(bundle: bundle.line, nodeID: nodeID, keyStorage: .software, confirmedAtConsole: false)
    )
  }

  func enrollment() -> GatewayEnrollment {
    let metrics = MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0)
    return GatewayEnrollment(
      stateDirectory: directory.path, database: database, transport: coordinator, clockGuard: clockGuard,
      clockOffsetRefuseMilliseconds: GatewayServer.clockOffsetRefuseMilliseconds,
      alerts: AlertSink(metrics: metrics, clock: clockGuard.clock, logger: scene.log.logger),
      logger: scene.log.logger)
  }

  func settle(_ enrollment: inout GatewayEnrollment) async throws -> EnrollmentProgress {
    for _ in 0..<20 {
      let progress = try await enrollment.advance()
      if progress != .advanced { return progress }
    }
    return .advanced
  }

  /// The operator approves the request the gateway made; the authority publishes the roster, then the response.
  func approve() throws {
    let files = EnrollmentFiles(stateDirectory: directory.path)
    let pending = try PendingEnrollment(restoring: try #require(try files.request()))
    let approval = try authority.approve(pending, grant: grant, chain: chain)
    let roster = approval.roster.encoded
    let response = approval.response
    coordinator.state.withLock {
      $0.rosters.append(roster)
      $0.responses[pending.requestID] = response
    }
  }

  /// Enrolls from the hand-off to the answer: what the gateway's enrollment came to.
  func run() async throws -> EnrollmentProgress {
    var enrollment = enrollment()
    #expect(try await settle(&enrollment) == .wait)
    try approve()
    return try await settle(&enrollment)
  }

  /// The names in the state directory, without the database's own files.
  var names: Set<String> {
    get throws {
      Set(
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
          !$0.hasPrefix("gateway.sqlite")
        })
    }
  }
}

/// A gateway enrolls as a node in the `model-gateway` role: its id is pinned with its key, beside the chain it
/// adopted, and the trust file is written.
@Test(.timeLimit(.minutes(1))) func aGatewayEnrollsAsAModelServingNode() async throws {
  let enrolling = try Enrolling()
  #expect(
    try GatewayEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database))
  #expect(try await enrolling.run() == .enrolled)
  #expect(try GatewayIdentity.pinnedNode(in: enrolling.database)?.nodeID == Enrolling.nodeID)
  #expect(try enrolling.names == [FleetTrustFile.name, NodeKeyFile.name])
  #expect(
    !(try GatewayEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database)))
  #expect(enrolling.scene.log.entries("enrollment_completed").count == 1)
  let identity = try GatewayIdentity.load(
    stateDirectory: enrolling.directory.path, database: enrolling.database)
  #expect(identity.nodeID == Enrolling.nodeID)
}

/// An identity that is not only a model gateway is never pinned: the enrollment ends with the standing's token,
/// nothing of it stays, and the gateway waits for another bundle. One that may route as the coordinator, or claim and
/// run jobs, is refused, as is one bound to no role that serves, and one under the coordinator's own id.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["model-gateway", "coordinator"], Enrolling.nodeID, "node_route_held"),
    (["model-gateway", "worker"], Enrolling.nodeID, "node_jobs_run_held"),
    (["worker"], Enrolling.nodeID, "node_model_serve_not_held"),
    ([], Enrolling.nodeID, "node_model_serve_not_held"),
    (["model-gateway"], "coordinator", "reserved_id"),
  ] as [([String], String, String)])
func anIdentityThatIsNotOnlyAGatewayIsNotPinned(roles: [String], nodeID: String, reason: String) async throws
{
  let enrolling = try Enrolling(nodeID: nodeID, roles: roles)
  #expect(try await enrolling.run() == .wait)
  #expect(enrolling.scene.log.entries("enrollment_failed").last?.metadata["reason"]?.description == reason)
  #expect(try enrolling.names.isEmpty)
  #expect(try GatewayIdentity.pinnedNode(in: enrolling.database) == nil)
  #expect(
    try GatewayEnrollment.isNeeded(stateDirectory: enrolling.directory.path, database: enrolling.database))
}

/// Under production trust the gateway pins nothing: the enrollment ends `production_trust`, and nothing stays.
@Test(.timeLimit(.minutes(1))) func aGatewayDoesNotEnrollUnderProductionTrust() async throws {
  let enrolling = try Enrolling(trust: .production)
  #expect(try await enrolling.run() == .wait)
  #expect(
    enrolling.scene.log.entries("enrollment_failed").last?.metadata["reason"]?.description
      == "production_trust")
  #expect(try enrolling.names.isEmpty)
  #expect(try GatewayIdentity.pinnedNode(in: enrolling.database) == nil)
}

/// The pin refuses a key other than the one the roster lists for the id, as a local failure: nothing is pinned.
@Test(.timeLimit(.minutes(1))) func thePinRefusesAKeyTheRosterDoesNotList() async throws {
  let scene = try GatewayScene()
  let database = try StateDatabase.open(
    GatewayDatabase.kind, in: scene.directory.path, at: scene.clock.unixSeconds)
  let pin = GatewayPin(
    stateDirectory: scene.directory.path, database: database, wallClock: scene.clock, logger: scene.log.logger
  )
  let adopted = AdoptedEnrollment(
    trust: Data(), nodeID: GatewayScene.gateway, requestID: UUID(),
    rosters: [scene.fleet.roster.encoded, scene.roster.encoded])
  await #expect {
    try await pin.pin(adopted, key: try SoftwareCompositeSigningKey(), under: scene.fleet.fleetTrust)
  } throws: { error in
    guard case .local(.adoption) = error as? EnrollmentStop else { return false }
    return true
  }
  #expect(try GatewayIdentity.pinnedNode(in: database) == nil)
  try await pin.pin(adopted, key: scene.gatewayKey, under: scene.fleet.fleetTrust)
  #expect(try GatewayIdentity.pinnedNode(in: database)?.nodeID == GatewayScene.gateway)
}
