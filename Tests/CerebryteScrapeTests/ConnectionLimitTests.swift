import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteScrape

// A listener's connection limit, and the descriptor check of the process that runs it (docs/operations.md,
// "Connection limits").

private let apiAndScrape = [
  DescriptorBudget.Listener(setting: "connections_max", maximum: 128),
  DescriptorBudget.Listener(setting: "metrics_scrape_connections_max", maximum: 8),
]

/// The descriptors already open, each listener's socket, limit and burst, and the reserve add up: at the process's
/// limit they fit, past it they do not, and the refusal names every figure.
@Test(.timeLimit(.minutes(1))) func theListenersAndTheReserveMustFitBesideTheDescriptorsAlreadyOpen() throws {
  try DescriptorBudget.check(
    apiAndScrape, reserved: 64, reserveSetting: "descriptors_reserved", in: .init(open: 37, limit: 245))
  let refusal = try #require(throws: DescriptorBudget.Exceeded.self) {
    try DescriptorBudget.check(
      apiAndScrape, reserved: 64, reserveSetting: "descriptors_reserved", in: .init(open: 37, limit: 244))
  }
  #expect(refusal.needed == 37 + 1 + 128 + 3 + 1 + 8 + 3 + 64)
  #expect(
    refusal.description
      == "the 37 descriptors already open, the server's event loops among them, the listeners' connection limits "
      + "(connections_max 128, metrics_scrape_connections_max 8), each with its listening socket and up to 3 more "
      + "connections in a burst, and the descriptors reserved (descriptors_reserved 64) need 245 open descriptors; "
      + "this process may open 244 (RLIMIT_NOFILE). Lower them, or raise the process's limit: under launchd, with "
      + "SoftResourceLimits NumberOfFiles in its property list")
}

/// A fixed reserve, as the worker's, has no setting to name.
@Test(.timeLimit(.minutes(1))) func aFixedReserveIsNamedByItsCount() throws {
  let scrape = [DescriptorBudget.Listener(setting: "metrics_scrape_connections_max", maximum: 8)]
  try DescriptorBudget.check(scrape, reserved: 64, reserveSetting: nil, in: .init(open: 10, limit: 86))
  let refusal = try #require(throws: DescriptorBudget.Exceeded.self) {
    try DescriptorBudget.check(scrape, reserved: 64, reserveSetting: nil, in: .init(open: 10, limit: 85))
  }
  #expect(refusal.description.contains("the descriptors reserved (64 held back) need 86 open descriptors"))
}

/// A soft limit past the kernel's ceiling reads as the ceiling: on macOS a process opens no more than
/// `kern.maxfilesperproc`, whatever its limit says. Unlimited, as RLIM_INFINITY is on macOS (`Int64.max`) or on Linux
/// (`UInt64.max`), and with no ceiling, it reads as no limit.
@Test(.timeLimit(.minutes(1))) func aLimitPastTheKernelsCeilingReadsAsTheCeiling() {
  #expect(DescriptorBudget.limit(soft: UInt64(Int64.max), ceiling: 245_760) == 245_760)
  #expect(DescriptorBudget.limit(soft: 1_048_576, ceiling: 245_760) == 245_760)
  #expect(DescriptorBudget.limit(soft: 256, ceiling: 245_760) == 256)
  #expect(DescriptorBudget.limit(soft: UInt64.max, ceiling: nil) == .max)
  #expect(DescriptorBudget.limit(soft: 1_024, ceiling: nil) == 1_024)
}

#if canImport(Darwin)
  /// The limit this process reads is no more than the kernel lets it open.
  @Test(.timeLimit(.minutes(1))) func thisProcessReadsNoMoreThanTheKernelsCeiling() throws {
    var ceiling: Int32 = 0
    var size = MemoryLayout<Int32>.size
    try #require(sysctlbyname("kern.maxfilesperproc", &ceiling, &size, nil, 0) == 0)
    #expect(DescriptorBudget.processLimit() <= Int64(ceiling))
  }
#endif

/// The count of this process's descriptors takes in those it holds. Other tests open and close their own as it
/// counts, so only a floor holds: the ones this test keeps open, beside standard input, output and error.
@Test(.timeLimit(.minutes(1))) func theDescriptorsOpenAreCountedWithThoseHeld() throws {
  let held = try (1...64).map { _ in try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null")) }
  defer { for handle in held { try? handle.close() } }
  #expect(try DescriptorBudget.current().open >= 64 + 3)
}

/// The burst the check allows for is what a listening socket accepts in one read: NIO's default, which Hummingbird
/// leaves as it is. A dependency that changed it would leave the check short.
@Test(.timeLimit(.minutes(1))) func theBurstIsWhatTheListeningSocketAcceptsInOneRead() async throws {
  let accepted = Mutex<UInt?>(nil)
  let application = Application(
    router: Router(),
    onServerRunning: { channel in
      let value = try? await channel.getOption(.maxMessagesPerRead).get()
      accepted.withLock { $0 = value }
    })
  try await application.test(.live) { _ in
    try await eventually { accepted.withLock { $0 } != nil }
  }
  #expect(accepted.withLock { $0 } == UInt(ConnectionLimit.acceptedPerRead))
  #expect(ConnectionLimit.burstOvershoot == 3)
}

/// A connection to the listener on `port` that has had one request answered: the listener holds it.
private func heldConnection(to port: Int, headers: HTTPFields) async throws -> TestClient {
  let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
  client.connect()
  #expect(try await client.get("/metrics", headers: headers).status == .ok)
  return client
}

/// At its limit the scrape listener stops accepting: the next connection waits unanswered until one it holds
/// closes, and the ones it holds are still served. Each pause is counted; the first in the window is logged. Run as
/// its process runs it: HummingbirdTesting's live mode binds an address of its own with a configuration that has no
/// connection limit.
@Test(.timeLimit(.minutes(1))) func aScrapeListenerAtItsLimitLeavesTheNextConnectionWaiting() async throws {
  let scene = try Scene()
  var settings = ScrapeSettings()
  settings.connectionsMaximum = 2
  let listener = ["listener": "scrape"]
  let listening = Mutex<Int?>(nil)
  let application = try scene.application(settings: settings) { port in listening.withLock { $0 = port } }
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually { listening.withLock { $0 } != nil }
  let port = try #require(listening.withLock { $0 })
  let first = try await heldConnection(to: port, headers: scene.authorized)
  let second = try await heldConnection(to: port, headers: scene.authorized)
  try await eventually { scene.metrics.value(MetricCatalogue.listenerAcceptPausedTotal, listener) == 1 }
  #expect(scene.metrics.value(MetricCatalogue.listenerConnections, listener) == 2)

  let waiting = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
  waiting.connect()
  let answered = Mutex(false)
  let answer = Task {
    let status = try await waiting.get("/metrics", headers: scene.authorized).status
    answered.withLock { $0 = true }
    return status
  }
  try await Task.sleep(for: .milliseconds(500))
  #expect(!answered.withLock { $0 })
  #expect(try await first.get("/metrics", headers: scene.authorized).status == .ok)

  try await second.shutdown()
  #expect(try await value(of: answer) == .ok)
  // Accepting it filled the listener again: a second pause, within the first's window.
  try await eventually { scene.metrics.value(MetricCatalogue.listenerAcceptPausedTotal, listener) == 2 }
  try await first.shutdown()
  try await waiting.shutdown()
  #expect(
    scene.log.lines("listener_connection_limit") == [
      ["listener": "scrape", "connections_max": "2", "suppressed": "0"]
    ])
  running.cancel()
  try await value(of: running)
}
