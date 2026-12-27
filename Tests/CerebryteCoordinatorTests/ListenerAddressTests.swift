import CerebryteCore
import CerebryteMetrics
import CerebryteTestSupport
import Hummingbird
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteScrape

// A listener bound to one address whose interface stops holding it receives nothing, so the coordinator checks and
// reports it (docs/operations.md, "A listener's address").

private let interval: Int64 = 10

private let held = InterfaceAddresses(
  held: [.ipv4([192, 0, 2, 10]), .ipv4([192, 0, 2, 11])], broadcast: [])
private let apiAddressGone = InterfaceAddresses(held: [.ipv4([192, 0, 2, 11])], broadcast: [])

/// The check as `serve` runs it, over interfaces the test sets, on a clock it advances.
private final class RunningCheck: Sendable {
  let log = CapturedLog()
  let metrics = MetricRegistry.forTests()
  private let clock = ManualSleepClock()
  private let interfaces = Mutex<InterfaceAddresses?>(held)
  private let reads = Mutex(0)
  private let task = Mutex<Task<Void, Never>?>(nil)

  init(
    _ listeners: [ListenerAddressService<ManualSleepClock>.Listener] = [
      .init(label: .api, address: "192.0.2.10"), .init(label: .scrape, address: "192.0.2.11"),
    ]
  ) {
    let logger = Logger(label: "test") { [log] _ in log }
    let service = ListenerAddressService(
      listeners: listeners, intervalSeconds: interval, sleeper: clock, metrics: metrics,
      alerts: alertSink(logger, metrics: metrics), logger: logger,
      interfaces: { [self] in
        reads.withLock { $0 += 1 }
        return interfaces.withLock { $0 }
      })
    task.withLock { $0 = Task { await service.run() } }
  }

  var readCount: Int { reads.withLock { $0 } }

  /// Waits for the check made at the start.
  func started() async throws {
    try await eventually { self.clock.sleeperCount == 1 }
  }

  /// One interval on, `addresses` being what the interfaces give, waited for until the check is made.
  func check(_ addresses: InterfaceAddresses?) async throws {
    interfaces.withLock { $0 = addresses }
    clock.advance(by: .seconds(interval))
    try await started()
  }

  func stop() async {
    let running = task.withLock { $0 }
    running?.cancel()
    await running?.value
  }

  func lines(_ message: String) -> [(level: Logger.Level, metadata: [String: String])] {
    log.all.filter { $0.1 == message }.map { ($0.0, $0.2.mapValues { "\($0)" }) }
  }

  func heldGauge(_ listener: ListenerLabel) -> Double? {
    metrics.value(MetricCatalog.listenerAddressHeld, ["listener": listener.rawValue])
  }

  func lost(_ listener: ListenerLabel) -> Double? {
    metrics.value(MetricCatalog.listenerAddressLostTotal, ["listener": listener.rawValue])
  }
}

@Test(.timeLimit(.minutes(1)))
func anAddressTheInterfacesDropIsAlertedAndCountedUntilItReturns() async throws {
  let check = RunningCheck()
  try await check.started()
  #expect(check.heldGauge(.api) == 1)
  #expect(check.heldGauge(.scrape) == 1)
  #expect(check.log.all.isEmpty)

  try await check.check(apiAddressGone)
  #expect(check.heldGauge(.api) == 0)
  #expect(check.heldGauge(.scrape) == 1)
  #expect(check.lost(.api) == 1)
  #expect(check.lost(.scrape) == nil)
  let alert = check.lines("listener_address_lost")
  #expect(alert.map(\.level) == [.warning])
  #expect(alert.first?.metadata == ["alert": "true", "listener": "api", "address": "192.0.2.10"])
  #expect(check.metrics.value(MetricCatalog.alertsTotal, ["alert": "listener_address_lost"]) == 1)

  try await check.check(apiAddressGone)
  try await check.check(apiAddressGone)
  #expect(check.lines("listener_address_lost").count == 1)
  #expect(check.lost(.api) == 1)

  try await check.check(held)
  #expect(check.heldGauge(.api) == 1)
  let returned = check.lines("listener_address_returned")
  #expect(returned.map(\.level) == [.info])
  #expect(
    returned.first?.metadata == ["listener": "api", "address": "192.0.2.10", "lost_seconds": "30"])

  try await check.check(apiAddressGone)
  #expect(check.lines("listener_address_lost").count == 2)
  #expect(check.lost(.api) == 2)
  await check.stop()
}

/// Interfaces that cannot be read say nothing of any address: what was last seen stands, held or not, and the failure
/// is counted each time and logged once until a read succeeds.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func interfacesThatCannotBeReadChangeNothing(lostBefore: Bool) async throws {
  let check = RunningCheck()
  try await check.started()
  if lostBefore { try await check.check(apiAddressGone) }
  let gauge: Double = lostBefore ? 0 : 1
  let alerts = lostBefore ? 1 : 0

  for failures in 1...3 {
    try await check.check(nil)
    #expect(check.metrics.value(MetricCatalog.listenerAddressCheckFailuresTotal) == Double(failures))
    #expect(check.heldGauge(.api) == gauge)
    #expect(check.heldGauge(.scrape) == 1)
  }
  #expect(check.lines("listener_address_lost").count == alerts)
  #expect(check.lines("listener_address_returned").isEmpty)
  #expect(check.lines("listener_address_check_failed").map(\.level) == [.warning])
  #expect(check.lines("listener_address_check_recovered").isEmpty)

  try await check.check(lostBefore ? apiAddressGone : held)
  let recovered = check.lines("listener_address_check_recovered")
  #expect(recovered.map(\.level) == [.info])
  #expect(recovered.first?.metadata == ["failed_checks": "3", "failed_seconds": "30"])
  #expect(check.lines("listener_address_lost").count == alerts)

  try await check.check(nil)
  #expect(check.lines("listener_address_check_failed").count == 2)
  #expect(check.metrics.value(MetricCatalog.listenerAddressCheckFailuresTotal) == 4)
  await check.stop()
}

/// A read that fails at the start leaves the address as the bind showed it, held.
@Test(.timeLimit(.minutes(1))) func anAddressBoundIsHeldUntilAReadSaysOtherwise() async throws {
  let log = CapturedLog()
  let metrics = MetricRegistry.forTests()
  let clock = ManualSleepClock()
  let logger = Logger(label: "test") { _ in log }
  let service = ListenerAddressService(
    listeners: [.init(label: .api, address: "192.0.2.10")], intervalSeconds: interval, sleeper: clock,
    metrics: metrics, alerts: alertSink(logger, metrics: metrics), logger: logger, interfaces: { nil })
  let running = Task { await service.run() }
  try await eventually { clock.sleeperCount == 1 }
  #expect(metrics.value(MetricCatalog.listenerAddressHeld, ["listener": "api"]) == 1)
  running.cancel()
  await running.value
}

/// A wildcard is on every interface, a loopback address cannot be lost (and Linux binds any in 127.0.0.0/8 while its
/// interface lists only 127.0.0.1), and what is not an address literal, a zone id among them, cannot be looked for.
/// None is checked, and each is said so once, with why.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("0.0.0.0", "unspecified"), ("::", "unspecified"), ("127.0.0.1", "loopback"), ("127.0.0.2", "loopback"),
    ("::1", "loopback"), ("coordinator.example", "not_an_address"), ("fe80::1%en0", "not_an_address"),
  ])
func aBindNotCheckedIsLoggedWithItsReason(address: String, reason: String) async throws {
  // The interfaces hold none of these.
  let check = RunningCheck([.init(label: .api, address: address)])
  await check.stop()
  #expect(check.readCount == 0)
  #expect(check.metrics.series(MetricCatalog.listenerAddressHeld).isEmpty)
  #expect(check.log.all.map(\.1) == ["listener_address_not_checked"])
  let line = check.lines("listener_address_not_checked").first
  #expect(line?.level == .info)
  #expect(line?.metadata == ["listener": "api", "address": address, "reason": reason])
}

/// The line is one for each listener not checked, at the start, and none for a listener that is checked.
@Test(.timeLimit(.minutes(1))) func onlyAListenerNotCheckedIsLoggedAsSuchAndOnlyOnce() async throws {
  let check = RunningCheck([
    .init(label: .api, address: "192.0.2.10"), .init(label: .scrape, address: "127.0.0.1"),
  ])
  try await check.started()
  try await check.check(held)
  try await check.check(held)
  #expect(
    check.lines("listener_address_not_checked").map(\.metadata) == [
      ["listener": "scrape", "address": "127.0.0.1", "reason": "loopback"]
    ])
  #expect(check.heldGauge(.api) == 1)
  await check.stop()
}

/// The application checks the address it listens on from its start, and not its scrape listener's loopback one.
@Test(
  .timeLimit(.minutes(1)),
  .enabled(if: addressBeyondLoopback() != nil, "this host has no address beyond loopback to listen on"))
func theApplicationChecksTheAddressItListensOn() async throws {
  let coordinator = try Coordinator()
  let directory = try TemporaryDirectory()
  let scrape = ScrapeListener.Configuration(
    address: try ScrapeAddress(host: "127.0.0.1", port: 0),
    token: try ScrapeToken.loadOrCreate(inStateDirectory: directory.path))
  let logger = Logger(label: "test")
  let port = Mutex<Int?>(nil)
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, clockGuard: coordinator.clockGuard,
    alerts: alertSink(logger, metrics: coordinator.queue.metrics),
    configuration: .init(host: try #require(addressBeyondLoopback()), port: 0),
    scrape: scrape, logger: logger, onServerRunning: { bound in port.withLock { $0 = bound } })
  try await serving(application, listening: port) { _ in
    try await eventually {
      coordinator.queue.metrics.series(MetricCatalog.listenerAddressHeld) == [["listener": "api"]: 1]
    }
  }
}
