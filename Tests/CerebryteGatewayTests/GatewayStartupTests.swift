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

/// The gateway runs until canceled: it starts, serves its table, and as it stops ends every session and writes its
/// clock's mark.
@Test(.timeLimit(.minutes(1))) func aGatewayRunsUntilCanceled() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let coordinator = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster)
  )
  let served = Mutex<Gateway?>(nil)
  let routes = try GatewayScene.routes
  let (directory, clocks, logger) = (scene.directory.path, scene.clocks, scene.log.logger)
  let run = Task {
    try await GatewayServer.run(
      stateDirectory: directory, carrier: coordinator, serverURL: GatewayScene.serverURL, routes: routes,
      settings: GatewaySettings(), clocks: clocks, logger: logger, sleeper: ContinuousClock(),
      serving: { gateway in served.withLock { $0 = gateway } })
  }
  do {
    var gateway: Gateway?
    for _ in 0..<500 where gateway == nil {
      try await Task.sleep(for: .milliseconds(10))
      gateway = served.withLock { $0.take() }
    }
    let phone = try scene.device(
      Fleet.phone, carrier: InProcessGatewayCarrier(try #require(gateway).sessions))
    #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  }
  run.cancel()
  try await run.value
  let started = try #require(scene.log.entries("gateway_started").first)
  #expect(started.metadata["node_id"]?.description == GatewayScene.gateway)
  #expect(started.metadata["routes"]?.description == "3")
  #expect(scene.log.entries("gateway_stopped").count == 1)
  #expect(scene.log.entries("session_closed").map { $0.metadata["reason"]?.description } == ["shutdown"])
  let database = try StateDatabase.open(GatewayDatabase.kind, in: directory, at: scene.clock.unixSeconds)
  let events = try database.withConnection { connection in
    try connection.row("SELECT count(*) FROM clock_events") { try $0.integer(0) }
  }
  #expect(events ?? 0 > 0)
}

/// A setting outside its range refuses the run before anything is opened.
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
      clocks: scene.clocks,
      logger: scene.log.logger, sleeper: ContinuousClock())
  }
  #expect(!FileManager.default.fileExists(atPath: scene.directory.file("gateway.sqlite")))
}
