import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteGateway
@testable import CerebryteScrape

// The gateway's scrape listener: the coordinator's and the worker's, run by the gateway over its own registry
// (docs/operations.md, "Scraping the metrics"). These start real listeners on loopback.

/// The header that presents the token file in `directory`.
private func bearer(in directory: String) throws -> HTTPFields {
  let text = try String(contentsOfFile: ScrapeToken.path(inStateDirectory: directory), encoding: .utf8)
  return [.authorization: "Bearer \(text)"]
}

/// The gateway of `scene` run against `coordinator` with a scrape listener on `port` of 127.0.0.1, 0 for one the
/// system picks, handing `listening` the port it listens on once it does.
private func running(
  _ scene: GatewayScene, against coordinator: FakeCoordinator, port: Int = 0,
  scrape settings: ScrapeSettings = ScrapeSettings(), gateway: GatewaySettings = GatewaySettings(),
  listening: @escaping @Sendable (Int?) -> Void = { _ in }
) throws -> Task<Void, any Error> {
  let routes = try GatewayScene.routes
  let (directory, clocks, logger) = (scene.directory.path, scene.clocks, scene.log.logger)
  let address = try ScrapeAddress(host: "127.0.0.1", port: port)
  let run = Task {
    try await GatewayServer.run(
      stateDirectory: directory, carrier: coordinator, serverURL: GatewayScene.serverURL, routes: routes,
      settings: gateway, credentials: FakeCredentials([fakeCredential]), clocks: clocks,
      logger: logger, sleeper: ContinuousClock(), scrape: .init(address: address, settings: settings),
      onScrapeListening: { listening($0) })
  }
  return run
}

/// Whether a TCP connection to `host` on `port` is taken.
private func connects(to host: String, port: Int) -> Bool {
  var hints = addrinfo()
  hints.ai_socktype = SOCK_STREAM
  var found: UnsafeMutablePointer<addrinfo>?
  guard getaddrinfo(host, "\(port)", &hints, &found) == 0, let first = found else { return false }
  defer { freeaddrinfo(found) }
  let socket = Darwin.socket(first.pointee.ai_family, SOCK_STREAM, 0)
  guard socket >= 0 else { return false }
  defer { Darwin.close(socket) }
  return Darwin.connect(socket, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0
}

/// The gateway serves its registry's text to a caller with the token and to no other, its series unlabeled by node
/// as the coordinator's are, each scrape counted; and on loopback alone, so the host's other addresses take no
/// connection on its port.
@Test(.timeLimit(.minutes(1))) func theGatewayServesItsMetricsToTheTokenAloneOnLoopback() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let coordinator = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster)
  )
  let port = Mutex<Int?>(nil)
  let run = try running(scene, against: coordinator) { bound in port.withLock { $0 = bound } }
  try await eventually { port.withLock { $0 } != nil }
  let bound = try #require(port.withLock { $0 })
  try await eventually { !scene.log.entries("gateway_started").isEmpty }
  let bearer = try bearer(in: scene.directory.path)
  let client = TestClient(host: "127.0.0.1", port: bound, configuration: .init(timeout: .seconds(20)))
  client.connect()
  let refused = try await client.get("/metrics")
  let mismatched = try await client.get(
    "/metrics", headers: [.authorization: "Bearer " + String(repeating: "0", count: 64)])
  let served = try await client.get("/metrics", headers: bearer)
  try await client.shutdown()
  let beyond = addressBeyondLoopback().map { connects(to: $0, port: bound) }
  run.cancel()
  try await run.value

  #expect(refused.status == .unauthorized)
  #expect(mismatched.status == .unauthorized)
  #expect(served.status == .ok)
  let text = served.body.map { String(buffer: $0) } ?? ""
  #expect(text.contains("cerebryte_model_usage_journal_rows 0\n"))
  #expect(text.contains("cerebryte_metrics_scrapes_total{result=\"token_required\"} 1\n"))
  #expect(text.contains("cerebryte_metrics_scrapes_total{result=\"token_mismatch\"} 1\n"))
  #expect(!text.contains("node=\""))
  #expect(beyond != true)
  #expect(connects(to: "127.0.0.1", port: bound) == false)
}

/// A listener that cannot bind its address stops the gateway as `metrics_listener_failed`, before it reads anything
/// of the coordinator: a configured scrape that never answers would go unnoticed.
@Test(.timeLimit(.minutes(1))) func aScrapeListenerThatCannotBindStopsTheGatewayFirst() async throws {
  let holder = try GatewayScene()
  let held = try ScrapeToken.loadOrCreate(inStateDirectory: holder.directory.path)
  let taken = Mutex<Int?>(nil)
  let holding = try ScrapeListener.makeApplication(
    configuration: .init(address: try ScrapeAddress(host: "127.0.0.1", port: 0), token: held),
    metrics: MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0), logger: holder.log.logger
  ) { bound in taken.withLock { $0 = bound } }
  let holdingRun = Task { try await holding.run() }
  defer { holdingRun.cancel() }
  try await eventually { taken.withLock { $0 } != nil }

  let scene = try GatewayScene()
  try scene.enrolled()
  let coordinator = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster)
  )
  let run = try running(scene, against: coordinator, port: try #require(taken.withLock { $0 }))
  await #expect {
    try await run.value
  } throws: { error in
    guard case .metricsListener = error as? GatewayStartupError else { return false }
    return (error as? GatewayStartupError)?.reason == "metrics_listener_failed"
  }
  #expect(coordinator.reads == (0, 0))
  #expect(scene.log.entries("gateway_started").isEmpty)
  #expect(scene.log.entries("metrics_listener_failed").count == 1)
}

/// The scrape token is made once the start's settings and trust are checked: a start they refuse makes none, and
/// one that passes them makes it, before it enrolls or reads anything of the coordinator. A token that cannot be
/// read stops the start as `metrics_listener_failed`.
@Test(.timeLimit(.minutes(1))) func aRefusedStartMakesNoScrapeToken() async throws {
  func refusal(of run: Task<Void, any Error>) async -> GatewayStartupError? {
    do {
      try await run.value
      return nil
    } catch {
      return error as? GatewayStartupError
    }
  }
  let production = try GatewayScene(trust: .production)
  try production.fleet.writeTrustFile(in: production.directory.path)
  let token = ScrapeToken.path(inStateDirectory: production.directory.path)
  let coordinator = FakeCoordinator(
    production, chain: [production.fleet.roster, production.roster],
    checkpoint: try production.fleet.checkpoint(of: production.roster))
  #expect(await refusal(of: try running(production, against: coordinator)) == .productionTrust)
  #expect(!FileManager.default.fileExists(atPath: token))
  var outOfRange = GatewaySettings()
  outOfRange.modelUsageReadsPerMinute = 0
  let unenrolled = try GatewayScene()
  let unread = FakeCoordinator(
    unenrolled, chain: [unenrolled.fleet.roster, unenrolled.roster],
    checkpoint: try unenrolled.fleet.checkpoint(of: unenrolled.roster))
  #expect(
    await refusal(of: try running(unenrolled, against: unread, gateway: outOfRange))?.reason
      == "setting_out_of_range")
  #expect(
    !FileManager.default.fileExists(atPath: ScrapeToken.path(inStateDirectory: unenrolled.directory.path)))

  let scene = try GatewayScene()
  try scene.enrolled()
  try "not a token".write(
    toFile: ScrapeToken.path(inStateDirectory: scene.directory.path), atomically: false, encoding: .utf8)
  try FileManager.default.setAttributes(
    [.posixPermissions: 0o600], ofItemAtPath: ScrapeToken.path(inStateDirectory: scene.directory.path))
  let malformed = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster)
  )
  #expect(await refusal(of: try running(scene, against: malformed))?.reason == "metrics_listener_failed")
  #expect(malformed.reads == (0, 0))
}

/// The scrape settings not at their defaults are logged as the gateway's own changed settings.
@Test(.timeLimit(.minutes(1))) func aScrapeSettingNotAtItsDefaultIsLogged() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let coordinator = FakeCoordinator(
    scene, chain: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster)
  )
  var settings = ScrapeSettings()
  settings.cacheSeconds = 5
  let run = try running(scene, against: coordinator, scrape: settings)
  try await eventually { !scene.log.entries("gateway_started").isEmpty }
  run.cancel()
  try await run.value
  let changed = scene.log.entries("gateway_setting_changed")
  #expect(changed.map { $0.metadata["setting"]?.description } == ["metrics_scrape_cache_seconds"])
  #expect(changed.first?.metadata["value"] == "5")
  #expect(changed.first?.metadata["default"] == "1")
}

/// The gateway holds back a fixed 64 descriptors beside its scrape listener's socket, its connections and their
/// burst of 3, as a worker does.
@Test(.timeLimit(.minutes(1))) func theGatewayChecksItsScrapeListenerAgainstTheDescriptorLimit() throws {
  let refusal = try #require(throws: DescriptorBudget.Exceeded.self) {
    try GatewayServer.checkDescriptors(scrape: ScrapeSettings(), in: .init(open: 10, limit: 85))
  }
  #expect(refusal.needed == 10 + 1 + 8 + 3 + 64)
  try GatewayServer.checkDescriptors(scrape: ScrapeSettings(), in: .init(open: 10, limit: 86))
}
