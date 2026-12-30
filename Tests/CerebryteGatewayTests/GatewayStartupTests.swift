import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
@_spi(Testing) import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// A gateway's start: the gates before it serves, its roster through its own session with the coordinator, and its run.

/// A trust file that is not a development fleet's is refused before the database is opened or made.
@Test(.timeLimit(.minutes(1))) func productionTrustIsRefusedBeforeAnythingIsOpened() throws {
  let scene = try GatewayScene(trust: .production)
  try scene.fleet.writeTrustFile(in: scene.directory.path)
  #expect(throws: GatewayStartupError.productionTrust) {
    try GatewayStartup.open(stateDirectory: scene.directory.path, clocks: scene.clocks)
  }
  #expect(!FileManager.default.fileExists(atPath: scene.directory.file("gateway.sqlite")))
}

/// A stored roster that does not let the gateway serve refuses the start, by the standing's token.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (GatewayScene.gateway, ["model-gateway", "coordinator"], GatewayStanding.routeHeld),
    (GatewayScene.gateway, ["model-gateway", "worker"], .jobsRunHeld),
    (GatewayScene.gateway, ["worker"], .modelServeNotHeld),
    ("coordinator", ["model-gateway"], .reservedID),
  ] as [(String, [String], GatewayStanding)])
func aRosterThatDoesNotLetTheGatewayServeRefusesTheStart(
  id: String, roles: [String], standing: GatewayStanding
) throws {
  let scene = try GatewayScene(gatewayID: id, gatewayRoles: roles)
  #expect(throws: GatewayStartupError.standing(standing)) { try scene.gateway(on: try scene.enrolled()) }
  #expect(GatewayStartupError.standing(standing).reason == standing.rawValue)
}

/// A gateway that never enrolled, or whose key file is not the key pinned, does not start.
@Test(.timeLimit(.minutes(1))) func aGatewayWithoutItsPinnedIdentityDoesNotStart() throws {
  let unenrolled = try GatewayScene()
  try unenrolled.fleet.writeTrustFile(in: unenrolled.directory.path)
  let empty = try StateDatabase.open(
    GatewayDatabase.kind, in: unenrolled.directory.path, at: unenrolled.clock.unixSeconds)
  #expect(throws: GatewayStartupError.identity(.notEnrolled)) { try unenrolled.gateway(on: empty) }

  let rekeyed = try GatewayScene()
  let database = try rekeyed.enrolled()
  try FileManager.default.removeItem(atPath: NodeKeyFile.path(in: rekeyed.directory.path))
  _ = try NodeKeyFile.create(at: NodeKeyFile.path(in: rekeyed.directory.path))
  #expect(throws: GatewayStartupError.identity(.keyNotPinned)) { try rekeyed.gateway(on: database) }
  #expect(GatewayStartupError.identity(.keyNotPinned).reason == "key_not_pinned")
}

/// The gateway catches its roster up through `readDirectory`, sent inside its own session with the coordinator; a
/// restart loads the chain it stored, verified again.
@Test(.timeLimit(.minutes(1))) func theRosterIsCaughtUpInsideTheCoordinatorSession() async throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let gateway = try scene.gateway(on: database)
  let coordinator = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster)
  )
  let clockGuard = gateway.gateway.clock.clockGuard
  let session = SessionClient(
    identity: gateway.gateway.identity.session, roster: gateway.roster, carrier: coordinator,
    clock: clockGuard.clock, signingClock: clockGuard.rawClock, logger: scene.log.logger)
  let directory = coordinatorDirectory(
    in: session, serverURL: GatewayScene.serverURL, logger: scene.log.logger)
  #expect(try await gateway.roster.refresh(through: directory).head.rosterVersion == 2)
  let next = try scene.fleet.successor(of: scene.roster) { _ in }
  coordinator.publish(next, checkpoint: try scene.fleet.checkpoint(of: next))
  #expect(try await gateway.roster.refresh(through: directory).head.rosterVersion == 3)
  #expect(coordinator.reads == (0, 2))
  #expect(scene.log.entries("roster_adopted").map { $0.metadata["source"]?.description } == ["directory"])
  #expect(
    gateway.metrics.series(MetricCatalog.authzRosterVersion) == [["verifier": "gateway"]: 3])
  await session.close()

  let restarted = try scene.gateway(on: database)
  #expect(restarted.roster.held.head.rosterVersion == 3)
}

/// A roster delivered that does not follow the chain held is refused, logged and not adopted.
@Test(.timeLimit(.minutes(1))) func aRefusedRosterIsLoggedAndNotAdopted() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let other = try GatewayScene()
  let foreign = try other.fleet.successor(of: other.roster) { _ in }
  #expect(
    !(try gateway.roster.receive(
      DeliveredRosters(rosters: [foreign.encoded], rosterVersion: foreign.rosterVersion, checkpoint: nil))))
  #expect(gateway.roster.held.head.rosterVersion == 2)
  #expect(scene.log.entries("roster_delivery_refused").count == 1)
}

/// The gateway run against `coordinator` until the test cancels it, and the gateway once it serves.
private func running(_ scene: GatewayScene, against coordinator: FakeCoordinator) async throws -> (
  gateway: Gateway, run: Task<Void, any Error>
) {
  let served = Mutex<Gateway?>(nil)
  let routes = try GatewayScene.routes
  let (directory, clocks, logger) = (scene.directory.path, scene.clocks, scene.log.logger)
  let run = Task {
    try await GatewayServer.run(
      stateDirectory: directory, carrier: coordinator, serverURL: GatewayScene.serverURL, routes: routes,
      settings: GatewaySettings(), credentials: FakeCredentials([fakeCredential]), clocks: clocks,
      logger: logger, sleeper: ContinuousClock(),
      serving: { gateway in served.withLock { $0 = gateway } })
  }
  var gateway: Gateway?
  for _ in 0..<500 where gateway == nil {
    try await Task.sleep(for: .milliseconds(10))
    gateway = served.withLock { $0.take() }
  }
  return (try #require(gateway), run)
}

/// The gateway runs until canceled: it starts, catches its roster up before it serves, serves its table with its
/// registry as a gateway's, and as it stops ends every session and writes its clock's mark.
@Test(.timeLimit(.minutes(1))) func aGatewayRunsUntilCanceled() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let next = try scene.fleet.successor(of: scene.roster) { _ in }
  let coordinator = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster, next], checkpoint: try scene.fleet.checkpoint(of: next))
  let run: Task<Void, any Error>
  do {
    let (gateway, started) = try await running(scene, against: coordinator)
    run = started
    #expect(gateway.roster.held.head.rosterVersion == 3)
    #expect(coordinator.reads.inside == 1)
    #expect(gateway.metrics.snapshot(collectedAt: 0).process.role == .gateway)
    let phone = try scene.device(
      Fleet.phone, chain: [scene.fleet.roster, scene.roster, next],
      carrier: InProcessGatewayCarrier(gateway.sessions))
    #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  }
  run.cancel()
  try await run.value
  let started = try #require(scene.log.entries("gateway_started").first)
  #expect(started.metadata["node_id"]?.description == GatewayScene.gateway)
  #expect(started.metadata["roster_version"]?.description == "3")
  #expect(started.metadata["routes"]?.description == "3")
  #expect(scene.log.entries("roster_refresh_failed").isEmpty)
  #expect(scene.log.entries("gateway_stopped").count == 1)
  // The table's lines, not the session client's with the coordinator, which carry the service.
  #expect(
    scene.log.entries("session_closed").filter { $0.metadata["service"] == nil }
      .map { $0.metadata["reason"]?.description } == ["shutdown"])
  let directory = scene.directory.path
  let database = try StateDatabase.open(GatewayDatabase.kind, in: directory, at: scene.clock.unixSeconds)
  let events = try database.withConnection { connection in
    try connection.row("SELECT count(*) FROM clock_events") { try $0.integer(0) }
  }
  #expect(events ?? 0 > 0)
}

/// A first read that gets no roster is logged, and the gateway serves on the roster it stored, within its bound.
@Test(.timeLimit(.minutes(1))) func aFirstReadThatFailsServesTheStoredRoster() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let coordinator = FakeCoordinator(scene, chain: [scene.fleet.roster, scene.roster], checkpoint: nil)
  coordinator.becomeUnreachable()
  let (gateway, run) = try await running(scene, against: coordinator)
  #expect(gateway.roster.held.head.rosterVersion == 2)
  #expect(scene.log.entries("roster_refresh_failed").count == 1)
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  run.cancel()
  try await run.value
}

/// A setting out of range refuses the run before anything is opened.
@Test(.timeLimit(.minutes(1))) func aSettingOutOfRangeRefusesTheRun() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.rosterRefreshSeconds = 5
  await #expect(
    throws: GatewayStartupError.setting(
      GatewaySettingOutOfRange(name: "roster_refresh_seconds", value: 5, range: 30...3_600))
  ) {
    try await GatewayServer.run(
      stateDirectory: scene.directory.path,
      carrier: FakeCoordinator(scene, chain: [scene.roster], checkpoint: nil),
      serverURL: GatewayScene.serverURL, routes: try GatewayScene.routes, settings: settings,
      credentials: FakeCredentials([fakeCredential]), clocks: scene.clocks,
      logger: scene.log.logger, sleeper: ContinuousClock())
  }
  #expect(!FileManager.default.fileExists(atPath: scene.directory.file("gateway.sqlite")))
}

/// An enrolled gateway with no credential, or one it cannot read, does not start, and logs nothing of it.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [CredentialReadError.missing, .unreadable(detail: "credential.sealed does not open")])
func aGatewayWithoutACredentialDoesNotStart(error: CredentialReadError) async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  await #expect(throws: GatewayStartupError.credential(error)) {
    try await GatewayServer.run(
      stateDirectory: scene.directory.path,
      carrier: FakeCoordinator(scene, chain: [scene.fleet.roster, scene.roster], checkpoint: nil),
      serverURL: GatewayScene.serverURL, routes: try GatewayScene.routes, settings: GatewaySettings(),
      credentials: FakeCredentials([], thenThrows: error), clocks: scene.clocks, logger: scene.log.logger,
      sleeper: ContinuousClock())
  }
  #expect(GatewayStartupError.credential(error).reason == error.reason)
  #expect(scene.log.entries("gateway_started").isEmpty)
}

/// Core dumps are off once the gateway turns them off, the hard limit too, so nothing it runs can turn them back
/// on: no dump of it can hold the credential. A refusal to turn them off refuses the start.
@Test(.timeLimit(.minutes(1))) func coreDumpsAreTurnedOff() throws {
  let asked = Mutex<[(Int32, rlim_t, rlim_t)]>([])
  try GatewayStartup.disableCoreDumps { resource, limit in
    asked.withLock { $0.append((resource, limit.pointee.rlim_cur, limit.pointee.rlim_max)) }
    return 0
  }
  #expect(asked.withLock { $0.map { [UInt64($0.0), $0.1, $0.2] } } == [[UInt64(RLIMIT_CORE), 0, 0]])
  #expect(throws: GatewayStartupError.coreDumps(errno: EPERM)) {
    try GatewayStartup.disableCoreDumps { _, _ in
      errno = EPERM
      return -1
    }
  }
  try GatewayStartup.harden(environment: [:])
  var limit = rlimit()
  #expect(getrlimit(RLIMIT_CORE, &limit) == 0)
  #expect(limit.rlim_cur == 0)
  #expect(limit.rlim_max == 0)
  #expect(GatewayStartupError.coreDumps(errno: EPERM).reason == "core_dumps_on")
}

/// CFNetwork's diagnostics would log what a request carries, the credential's header among it, so a gateway whose
/// environment turns them on, to any level, is refused.
@Test(.timeLimit(.minutes(1))) func aGatewayWithNetworkDiagnosticsOnDoesNotStart() throws {
  for value in ["1", "3", "0", ""] {
    #expect(throws: GatewayStartupError.networkDiagnostics) {
      try GatewayStartup.harden(environment: ["CFNETWORK_DIAGNOSTICS": value])
    }
  }
  try GatewayStartup.harden(environment: ["CFNETWORK_DIAGNOSTICS_OTHER": "1", "PATH": "/usr/bin"])
  #expect(GatewayStartupError.networkDiagnostics.reason == "network_diagnostics_on")
}

/// A fixed hash seed would let a client choose member names whose hashes collide, so a gateway whose environment
/// sets one, to any value, is refused.
@Test(.timeLimit(.minutes(1))) func aGatewayWithDeterministicHashingDoesNotStart() throws {
  for value in ["1", "0", ""] {
    #expect(throws: GatewayStartupError.deterministicHashing) {
      try GatewayStartup.harden(environment: ["SWIFT_DETERMINISTIC_HASHING": value])
    }
  }
  #expect(GatewayStartupError.deterministicHashing.reason == "deterministic_hashing_on")
}

/// The gateway hardens itself first, before anything is read: by the time it reads the credential, core dumps are
/// off and the environment is checked.
@Test(.timeLimit(.minutes(1))) func theGatewayHardensItselfBeforeItReadsTheCredential() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let hardened = Mutex(false)
  let readHardened = Mutex<[Bool]>([])
  let credentials = FakeCredentials([]) {
    var limit = rlimit()
    let off = getrlimit(RLIMIT_CORE, &limit) == 0 && limit.rlim_cur == 0 && limit.rlim_max == 0
    readHardened.withLock { $0.append(hardened.withLock { $0 } && off) }
  }
  await #expect(throws: GatewayStartupError.credential(.missing)) {
    try await GatewayServer.run(
      stateDirectory: scene.directory.path,
      carrier: FakeCoordinator(scene, chain: [scene.fleet.roster, scene.roster], checkpoint: nil),
      serverURL: GatewayScene.serverURL, routes: try GatewayScene.routes, settings: GatewaySettings(),
      credentials: credentials, clocks: scene.clocks, logger: scene.log.logger, sleeper: ContinuousClock(),
      hardening: { () throws(GatewayStartupError) in
        try GatewayStartup.harden(environment: [:])
        hardened.withLock { $0 = true }
      })
  }
  #expect(readHardened.withLock { $0 } == [true])
  // A refusal to harden ends the start before the credential, or anything else, is read.
  let unread = FakeCredentials([]) { Issue.record("the credential was read by a start that was refused") }
  await #expect(throws: GatewayStartupError.networkDiagnostics) {
    try await GatewayServer.run(
      stateDirectory: scene.directory.path,
      carrier: FakeCoordinator(scene, chain: [scene.fleet.roster, scene.roster], checkpoint: nil),
      serverURL: GatewayScene.serverURL, routes: try GatewayScene.routes, settings: GatewaySettings(),
      credentials: unread, clocks: scene.clocks, logger: scene.log.logger, sleeper: ContinuousClock(),
      hardening: { () throws(GatewayStartupError) in throw .networkDiagnostics })
  }
  #expect(unread.reads == 0)
}
