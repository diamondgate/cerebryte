import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteSessionServer
@_spi(Testing) import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteGateway

/// What a test logger was given. One is shared by every copy of its logger, which a server's connections set metadata
/// on at once, so the metadata is behind a lock.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(level: Logger.Level, message: String, metadata: Logger.Metadata)]>([])
  private let heldMetadata = Mutex<Logger.Metadata>([:])
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(level: Logger.Level, message: String, metadata: Logger.Metadata)] { entries.withLock { $0 } }

  /// The entries with this message.
  func entries(_ message: String) -> [(level: Logger.Level, message: String, metadata: Logger.Metadata)] {
    all.filter { $0.message == message }
  }

  var metadata: Logger.Metadata {
    get { heldMetadata.withLock { $0 } }
    set { heldMetadata.withLock { $0 = newValue } }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { heldMetadata.withLock { $0[key] } }
    set { heldMetadata.withLock { $0[key] = newValue } }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.level, event.message.description, event.metadata ?? [:])) }
  }

  var logger: Logger { Logger(label: "test") { _ in self } }
}

/// The test fleet at roster version 2, which adds a model gateway, ``gateway``, a node in the built-in
/// `model-gateway` role with a software key in the gateway's state directory; the coordinator's own identity,
/// ``coordinator``; a `model-user` role granting `model.invoke`, bound to the phone for the routes `claude-opus` and
/// `local-*`, to the laptop for every route, and to a tablet, ``tablet``, for none of the gateway's; and the routes
/// the gateway serves, ``routes``.
struct GatewayScene {
  static let gateway = "gateway-1"
  static let coordinator = "coordinator-1"
  static let tablet = "tablet"
  static let routesFile = """
    {"routes":[\(route("claude-opus", model: "model-large")),\
    \(route("local-small", model: "model-small")),\
    \(route("claude-haiku", model: "model-fast"))]}
    """

  /// A route of the routes file named `name`, sending to `model`, its other members as given.
  static func route(
    _ name: String, model: String, maxTokens: Int = 32_000, versions: String = #"["2023-06-01"]"#,
    betas: String = "[]", more: String = ""
  ) -> String {
    #"{"name":"\#(name)","dialect":"anthropic-messages","model":"\#(model)","max_tokens":\#(maxTokens),"#
      + #""prices":{"input":3000000,"output":15000000,"cache_write":3750000,"cache_read":300000},"#
      + #""versions":\#(versions),"betas":\#(betas)\#(more)}"#
  }

  static var routes: ModelRoutes { get throws { try ModelRoutes(parsing: Data(routesFile.utf8)) } }

  let fleet: Fleet
  let directory: TemporaryDirectory
  let gatewayID: String
  let gatewayKey: SoftwareCompositeSigningKey
  let coordinatorKey: SoftwareCompositeSigningKey
  let tabletKey: SoftwareCompositeSigningKey
  /// Version 2.
  let roster: VerifiedRoster
  let log = CapturedLog()
  var clock: ManualClock { fleet.clock }

  /// - Parameter gatewayRoles: the roles the gateway's identity is bound to.
  init(
    trust: Fleet.Trust = .development, gatewayID: String = gateway, gatewayRoles: [String] = ["model-gateway"]
  ) throws {
    fleet = try Fleet(trust: trust)
    directory = try TemporaryDirectory()
    self.gatewayID = gatewayID
    gatewayKey = try NodeKeyFile.create(at: NodeKeyFile.path(in: directory.path))
    coordinatorKey = try SoftwareCompositeSigningKey()
    tabletKey = try SoftwareCompositeSigningKey()
    let keys = (gateway: gatewayKey, coordinator: coordinatorKey, tablet: tabletKey)
    roster = try fleet.successor(of: fleet.roster) { document in
      document.roles += Self.roles
      document.identities += [
        Self.identity(gatewayID, .node, keys.gateway, gatewayRoles.map { Self.binding($0) }),
        Self.identity(Self.coordinator, .node, keys.coordinator, [Self.binding("coordinator")]),
        Self.identity(
          Self.tablet, .clientDevice, keys.tablet, [Self.binding("model-user", routes: ["none-*"])]),
      ]
      Self.bind(&document, Fleet.phone, Self.binding("model-user", routes: ["claude-opus", "local-*"]))
      Self.bind(&document, Fleet.laptop, Self.binding("model-user"))
    }
  }

  static let roles = [
    RosterRole(
      name: "model-gateway", builtin: true,
      grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
        Grant(permission: $0, scope: GrantScope(), condition: .none)
      }),
    RosterRole(
      name: "model-user", builtin: false,
      grants: [Grant(permission: "model.invoke", scope: GrantScope(), condition: .none)]),
  ]

  static func binding(_ role: String, routes: [String]? = nil, expires: Int64? = nil) -> RoleBinding {
    RoleBinding(role: role, scope: routes.map { GrantScope(modelRoutes: $0) }, expires: expires)
  }

  static func identity(
    _ id: String, _ kind: IdentityKind, _ key: SoftwareCompositeSigningKey, _ bindings: [RoleBinding]
  ) -> RosterIdentity {
    RosterIdentity(
      id: id, kind: kind, owner: "operator",
      identityKey: RosterPublicKey(
        publicKey: key.publicKey.rawRepresentation,
        protection: KeyProtection(mldsa: .software, ecdsa: .software)),
      presenceKey: nil, deviceClass: "mac", labels: [], bindings: bindings, status: .active, expires: nil,
      capacityCaps: kind == .node ? Fleet.defaultCaps : nil)
  }

  static func bind(_ document: inout RosterDocument, _ id: String, _ binding: RoleBinding) {
    for index in document.identities.indices where document.identities[index].id == id {
      document.identities[index].bindings.append(binding)
    }
  }

  /// The next roster after `current`, with the gateway's entry changed by `change`.
  func changingGateway(
    of current: VerifiedRoster, _ change: @escaping (inout RosterIdentity) -> Void
  ) throws -> VerifiedRoster {
    let id = gatewayID
    return try fleet.successor(of: current) { document in
      for index in document.identities.indices where document.identities[index].id == id {
        change(&document.identities[index])
      }
    }
  }

  /// The state directory as enrollment leaves it: `gateway.sqlite` with `chain` stored, a checkpoint of its head
  /// issued now, and the gateway's id pinned with its key; and the trust file.
  @discardableResult
  func enrolled(chain: [VerifiedRoster]? = nil) throws -> Database {
    let chain = chain ?? [fleet.roster, roster]
    let database = try StateDatabase.open(GatewayDatabase.kind, in: directory.path, at: clock.unixSeconds)
    try fleet.writeTrustFile(in: directory.path)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: clock)
    let held = try #require(store.adopt(sequence: chain.map(\.encoded), onto: nil).held)
    _ = try store.adoptCheckpoint(try fleet.checkpoint(of: held.head), onto: held)
    let (id, publicKey) = (gatewayID, gatewayKey.publicKey)
    try database.withConnection { connection in
      try GatewayIdentity.pin(id, publicKey: publicKey, in: connection, at: Fleet.start)
    }
    return database
  }

  /// The machine's clocks as the gateway reads them, following the fleet's clock.
  var clocks: NodeClocks { .following(clock, markWriteInterval: ClockGuard.workerMarkWriteInterval) }

  /// The enrolled gateway composed on `database`, as a start composes it, sending to the provider through
  /// `transport`, which reaches no network.
  func gateway(
    on database: Database, settings: GatewaySettings = GatewaySettings(),
    transport: FakeTransport = FakeTransport([]), routes: ModelRoutes? = nil,
    interleaving: GatewaySessions.Interleaving = GatewaySessions.Interleaving(),
    requestInterleaving: ModelRequests.Interleaving = ModelRequests.Interleaving()
  ) throws -> ComposedGateway {
    let gateway = try composed(
      on: database, settings: settings, upstream: transport, routes: routes, interleaving: interleaving,
      requestInterleaving: requestInterleaving)
    return ComposedGateway(
      gateway: gateway, metrics: gateway.metrics, database: database, transport: transport,
      replaysAtStart: try replayRecords(in: database))
  }

  /// The enrolled gateway composed on `database`, as a start composes it, sending to the provider through
  /// `upstream`.
  func composed(
    on database: Database, settings: GatewaySettings = GatewaySettings(), upstream: any UpstreamTransport,
    routes: ModelRoutes? = nil, interleaving: GatewaySessions.Interleaving = GatewaySessions.Interleaving(),
    requestInterleaving: ModelRequests.Interleaving = ModelRequests.Interleaving()
  ) throws -> Gateway {
    let clockGuard = try clocks.clockGuard(on: database)
    let metrics = MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0)
    let alerts = AlertSink(metrics: metrics, clock: clockGuard.clock, logger: log.logger)
    let clock = GatewayClock(clockGuard: clockGuard, alerts: alerts, metrics: metrics, logger: log.logger)
    return try Gateway(
      stateDirectory: directory.path, database: database, clock: clock, routes: routes ?? Self.routes,
      settings: settings, credentials: FakeCredentials([fakeCredential]), transport: upstream,
      metrics: metrics, alerts: alerts, logger: log.logger, interleaving: interleaving,
      requestInterleaving: requestInterleaving)
  }

  /// A device's session client with the gateway, as `id`, holding `chain`, by default versions 1 and 2, with a
  /// checkpoint of its head issued now, over `carrier`, judging time by `clock`, by default the fleet's, and logging to
  /// `logger`, by default the scene's.
  func device(
    _ id: String, key: (any CompositeSigningKey)? = nil, chain: [VerifiedRoster]? = nil,
    carrier: any SessionCarrier, clock deviceClock: ManualClock? = nil, logger: Logger? = nil
  ) throws -> DeviceSession {
    let clock = deviceClock ?? clock
    let logger = logger ?? log.logger
    let chain = chain ?? [fleet.roster, roster]
    let directory = try TemporaryDirectory()
    let database = try StateDatabase.open(GatewayDatabase.kind, in: directory.path, at: clock.unixSeconds)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: clock)
    let held = try #require(store.adopt(sequence: chain.map(\.encoded), onto: nil).held)
    _ = try store.adoptCheckpoint(try fleet.checkpoint(of: held.head), onto: held)
    let identity = SessionIdentity(id: id, key: key ?? fleet.key(id))
    let deviceRoster = try GatewayRoster(
      database: database, trust: fleet.fleetTrust, identity: identity, clock: clock, signingClock: clock,
      metrics: MetricRegistry(role: .client, nodeID: nil, startedAt: 0), logger: logger)
    let client = SessionClient(
      identity: identity, roster: deviceRoster, carrier: carrier,
      responder: .serving(.model, id: gatewayID), clock: clock, logger: logger)
    return DeviceSession(
      directory: directory, client: client,
      api: Client(serverURL: Self.serverURL, transport: SessionClientTransport(client: client)))
  }

  /// Unused by the sessions; the generated client needs one.
  static let serverURL = URL(fileURLWithPath: "/")
}

/// A gateway as the tests drive it: composed as a start composes it, with its registry.
struct ComposedGateway {
  let gateway: Gateway
  let metrics: MetricRegistry
  let database: Database
  /// What the gateway sends to the provider through.
  let transport: FakeTransport
  /// The replay records `database` held as the gateway was composed on it.
  let replaysAtStart: Int64

  var sessions: GatewaySessions { gateway.sessions }
  var roster: GatewayRoster { gateway.roster }
  var requests: ModelRequests { gateway.requests }
}

/// A device's side of a routed session with the gateway, and the gateway's API client carried in it.
struct DeviceSession {
  let directory: TemporaryDirectory
  let client: SessionClient
  let api: Client

  /// The route names the gateway lists, or the reason it refused the listing.
  func listing() async throws -> Result<[String], ListingRefusal> {
    switch try await api.listModelRoutes() {
    case .ok(let ok): return .success(try ok.body.json.routes.map(\.name))
    case .forbidden(let problem): return .failure(ListingRefusal(403, try problem.body.json.reason))
    case .serviceUnavailable(let problem): return .failure(ListingRefusal(503, try problem.body.json.reason))
    case .default(let status, let problem):
      return .failure(ListingRefusal(status, try problem.body.json.reason))
    }
  }
}

struct ListingRefusal: Error, Equatable {
  let status: Int
  let reason: String

  init(_ status: Int, _ reason: String) {
    self.status = status
    self.reason = reason
  }
}

/// Carries a device's session to the gateway's table in process, from `origin`, as its link will.
final class InProcessGatewayCarrier: SessionCarrier {
  let sessions: GatewaySessions
  let origin: RequestOrigin

  init(_ sessions: GatewaySessions, from origin: RequestOrigin = .direct) {
    self.sessions = sessions
    self.origin = origin
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> { throw NotCarried() }

  func responder() async throws -> CarrierAnswer<ResponderHint> { throw NotCarried() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    do {
      return .answer(try sessions.open(hello, from: origin))
    } catch {
      return .refused(CoordinatorProblem(status: error.status, reason: error.reason))
    }
  }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    do {
      return .answer(try await sessions.exchange(frame, from: origin))
    } catch {
      return .refused(CoordinatorProblem(status: error.status, reason: error.reason))
    }
  }
}

struct NotCarried: Error {}

/// The reason the gateway refused with, as the generated client throws it, through any outcome left unknown.
func refusedReason(_ error: any Error) -> String? {
  switch (error as? ClientError)?.underlyingError ?? error {
  case ClientFailure.refused(let problem): problem.reason
  case ClientFailure.outcomeUnknown(let failure): refusedReason(failure)
  default: nil
  }
}

/// A file of the repository, found from this one.
func repositoryFile(_ path: String) -> URL {
  URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(path)
}

/// How many replay records `database` holds.
func replayRecords(in database: Database) throws -> Int64 {
  try database.withConnection { try $0.row("SELECT count(*) FROM replay_entries") { try $0.integer(0) } } ?? 0
}

/// A test run again in a process of its own, by the runner that runs this one, `swift test`'s or CI's: its
/// arguments name the test bundle, and a filter picks the one test.
enum Alone {
  static let variable = "CEREBRYTE_TEST_ALONE"
  static var isAlone: Bool { ProcessInfo.processInfo.environment[variable] == "1" }

  /// Whether the test can run alone: under CI it always runs, so a runner whose arguments are not recognized fails
  /// it rather than skipping it unseen.
  static var isPossible: Bool { runner != nil || ProcessInfo.processInfo.environment["CI"] != nil }

  /// The runner and the arguments before its filter, when it is one that names its bundle.
  static let runner: (URL, [String])? = {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: "--test-bundle-path"), index + 1 < arguments.count,
      let first = arguments.first
    else { return nil }
    let bundle = arguments[index + 1]
    return (
      URL(fileURLWithPath: first),
      ["--test-bundle-path", bundle, bundle, "--testing-library", "swift-testing"]
    )
  }()

  /// Runs the test `name` alone, and records an issue unless it ran and passed.
  static func run(_ name: String) throws {
    let (executable, arguments) = try #require(runner)
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments + ["--filter", name]
    process.environment = ProcessInfo.processInfo.environment.merging([variable: "1"]) { $1 }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let shown = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "\(shown)")
    #expect(shown.contains("Test run with 1 test"), "\(shown)")
  }
}

extension Result {
  /// Whether it is a success.
  var isSuccess: Bool {
    guard case .success = self else { return false }
    return true
  }
}
