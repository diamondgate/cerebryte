import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import ServiceLifecycle
import Synchronization
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The scrape listener (docs/operations.md, "Scraping the metrics"): the token before anything else, then one read,
// the metrics as text; every refusal counted and logged at most once per window for each reason.

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(String, Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func lines(_ message: String) -> [Logger.Metadata] {
    entries.withLock { $0.filter { $0.0 == message }.map(\.1) }
  }

  /// Every message and metadata value logged, as one text.
  var everything: String {
    entries.withLock { entries in
      entries.map { message, metadata in
        ([message] + metadata.values.map(\.description)).joined(separator: " ")
      }
      .joined(separator: "\n")
    }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.message.description, event.metadata ?? [:])) }
  }
}

/// A listener over a registry of its own, with the token of a state directory of its own. Unchecked: the state
/// directory is only read once made, and everything else is sendable.
struct Scene: @unchecked Sendable {
  let state: TemporaryDirectory
  let token: String
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let clock = ManualClock(1_700_000_000)
  let uptime = ManualSleepClock()
  let log = CapturedLog()

  init() throws {
    state = try TemporaryDirectory()
    _ = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
    token = try String(contentsOfFile: ScrapeToken.path(inStateDirectory: state.path), encoding: .utf8)
  }

  func application(
    settings: ScrapeSettings = ScrapeSettings(), host: String = "127.0.0.1",
    onServerRunning: @escaping @Sendable (Int?) async -> Void = { _ in }
  ) throws -> some ApplicationProtocol {
    let configuration = ScrapeListener.Configuration(
      address: try ScrapeAddress(host: host, port: 0),
      token: try ScrapeToken.loadOrCreate(inStateDirectory: state.path), settings: settings)
    let log = self.log
    return try ScrapeListener.makeApplication(
      configuration: configuration, metrics: metrics, clock: clock, uptime: uptime,
      logger: Logger(label: "test") { _ in log }, onServerRunning: onServerRunning)
  }

  var authorized: HTTPFields { [.authorization: "Bearer \(token)"] }

  func scrapes() -> [[String: String]: Double] { metrics.series(MetricCatalogue.metricsScrapesTotal) }
}

private func result(_ value: String) -> [String: String] { ["result": value] }

private struct Problem: Decodable, Equatable {
  let reason: String
}

extension TestResponse {
  fileprivate var problem: Problem? { try? JSONDecoder().decode(Problem.self, from: Data(buffer: body)) }
  fileprivate var text: String { String(decoding: Data(buffer: body), as: UTF8.self) }
}

/// Without the token, every request is answered the same, whatever its method or path: 401 and the one reason.
@Test(.timeLimit(.minutes(1))) func withoutTheTokenNothingIsAnsweredButThatItIsRequired() async throws {
  let scene = try Scene()
  try await scene.application().test(.router) { client in
    var answers: [TestResponse] = []
    for path in ["/metrics", "/", "/health", "/jobs", "/metrics/text", "/sessions", "/metrics?x=1"] {
      for method in [HTTPRequest.Method.get, .post, .put, .delete, .head] {
        answers.append(try await client.execute(uri: path, method: method))
      }
    }
    for answer in answers {
      #expect(answer.status == .unauthorized)
      #expect(answer.headers[.wwwAuthenticate] == "Bearer")
      #expect(answer.headers[.contentType] == "application/json; charset=utf-8")
    }
    let bodies = Set(answers.filter { $0.body.readableBytes > 0 }.map(\.text))
    #expect(bodies == [#"{"reason":"scrape_token_required"}"#])
  }
  #expect(scene.scrapes() == [result("token_required"): 35])
}

/// Another token, another scheme, the token with anything added, or two credentials: refused as without one. (Space
/// around a field's value is not part of it.)
@Test(.timeLimit(.minutes(1))) func anythingButTheTokenIsRefused() async throws {
  let scene = try Scene()
  let other = scene.token.hasPrefix("0") ? "1" + scene.token.dropFirst() : "0" + scene.token.dropFirst()
  let mismatched: [String] = [
    "Bearer \(other)", "Bearer \(scene.token.dropLast())", "Bearer \(scene.token)0", "Bearer  \(scene.token)",
    "Bearer \(scene.token.uppercased())", "Bearer x\(scene.token)",
  ]
  let required: [String] = ["Basic \(scene.token)", scene.token, "Bearer", "Bearer ", "Token \(scene.token)"]
  try await scene.application().test(.router) { client in
    for field in mismatched + required {
      let answer = try await client.execute(uri: "/metrics", method: .get, headers: [.authorization: field])
      #expect(answer.status == .unauthorized, "\(field)")
      #expect(answer.problem == Problem(reason: "scrape_token_required"), "\(field)")
    }
    var twice = HTTPFields()
    twice[values: .authorization] = ["Bearer \(scene.token)", "Bearer \(scene.token)"]
    #expect(try await client.execute(uri: "/metrics", method: .get, headers: twice).status == .unauthorized)
  }
  let counted = scene.scrapes()
  #expect(counted[result("token_mismatch")] == Double(mismatched.count))
  #expect(counted[result("token_required")] == Double(required.count + 1))
  #expect(counted[result("served")] == nil)
}

@Test(.timeLimit(.minutes(1))) func withTheTokenTheMetricsAreServedAsText() async throws {
  let scene = try Scene()
  scene.metrics.set(MetricCatalogue.rosterEpoch, to: 7)
  try await scene.application().test(.router) { client in
    let answer = try await client.execute(uri: "/metrics", method: .get, headers: scene.authorized)
    #expect(answer.status == .ok)
    #expect(answer.headers[.contentType] == "text/plain; version=0.0.4")
    let lines = answer.text.split(separator: "\n")
    #expect(lines.contains("# TYPE cerebryte_roster_epoch gauge"))
    #expect(lines.contains("cerebryte_roster_epoch 7"))
    #expect(lines.contains("cerebryte_start_time_seconds 1700000000"))
    // The scheme is case-insensitive.
    let lowercase: HTTPFields = [.authorization: "bearer \(scene.token)"]
    #expect(try await client.execute(uri: "/metrics", method: .get, headers: lowercase).status == .ok)
  }
  #expect(scene.scrapes() == [result("served"): 2])
}

/// With the token, only GET /metrics with no query and no body is answered; nothing of the control API is here.
@Test(.timeLimit(.minutes(1))) func withTheTokenEverythingElseIsRefused() async throws {
  let scene = try Scene()
  try await scene.application().test(.router) { client in
    let headers = scene.authorized
    for path in ["/", "/health", "/jobs", "/metrics/text", "/metrics/", "//metrics", "/sessions", "/METRICS"]
    {
      let answer = try await client.execute(uri: path, method: .get, headers: headers)
      #expect(answer.status == .notFound, "\(path)")
      #expect(answer.problem == Problem(reason: "not_found"), "\(path)")
    }
    for method in [HTTPRequest.Method.post, .put, .delete, .patch, .head, .options] {
      let answer = try await client.execute(uri: "/metrics", method: method, headers: headers)
      #expect(answer.status == .methodNotAllowed, "\(method)")
      #expect(answer.headers[.allow] == "GET")
    }
    let query = try await client.execute(uri: "/metrics?name=cerebryte_nodes", method: .get, headers: headers)
    #expect(query.status == .badRequest)
    #expect(query.problem == Problem(reason: "query_not_allowed"))
    let withBody = try await client.execute(
      uri: "/metrics", method: .get, headers: headers, body: ByteBuffer(string: "x"))
    #expect(withBody.status == .badRequest)
    #expect(withBody.problem == Problem(reason: "body_not_allowed"))
    // A chunked body carries no length.
    var chunked = headers
    chunked[.transferEncoding] = "chunked"
    let withChunks = try await client.execute(uri: "/metrics", method: .get, headers: chunked)
    #expect(withChunks.status == .badRequest)
    #expect(withChunks.problem == Problem(reason: "body_not_allowed"))
  }
  #expect(
    scene.scrapes() == [
      result("not_found"): 8, result("method_not_allowed"): 6, result("query_not_allowed"): 1,
      result("body_not_allowed"): 2,
    ])
}

/// A scraper's usual `Accept` is answered; one that excludes the text format is refused and counted.
@Test(.timeLimit(.minutes(1))) func theTextIsAnsweredToAScrapersAcceptAndRefusedToOneExcludingIt()
  async throws
{
  let scene = try Scene()
  try await scene.application().test(.router) { client in
    var headers = scene.authorized
    // As Prometheus 2 and 3 send it, and with no preference at all.
    let usual = [
      "application/openmetrics-text;version=1.0.0;q=0.75,text/plain;version=0.0.4;q=0.5,*/*;q=0.1",
      "application/openmetrics-text;version=1.0.0;escaping=allow-utf-8;q=0.6,"
        + "application/openmetrics-text;version=0.0.1;q=0.5,text/plain;version=1.0.0;escaping=allow-utf-8;q=0.4,"
        + "text/plain;version=0.0.4;q=0.3,*/*;q=0.2",
      "text/plain", "*/*",
    ]
    for accept in usual {
      headers[.accept] = accept
      let answer = try await client.execute(uri: "/metrics", method: .get, headers: headers)
      #expect(answer.status == .ok, "\(accept)")
    }
    headers[.accept] = "application/json"
    let excluding = try await client.execute(uri: "/metrics", method: .get, headers: headers)
    #expect(excluding.status == .notAcceptable)
    #expect(excluding.problem == Problem(reason: "not_acceptable"))
  }
  #expect(scene.scrapes() == [result("served"): 4, result("not_acceptable"): 1])
}

/// Refusals are logged once per reason per window, with the count of those not logged since.
@Test(.timeLimit(.minutes(1))) func refusalsAreLoggedOncePerReasonPerWindow() async throws {
  let scene = try Scene()
  var settings = ScrapeSettings()
  settings.refusalLogWindowSeconds = 30
  try await scene.application(settings: settings).test(.router) { client in
    for _ in 0..<3 { _ = try await client.execute(uri: "/metrics", method: .get) }
    _ = try await client.execute(uri: "/", method: .get, headers: scene.authorized)
    scene.clock.advance(by: 30)
    _ = try await client.execute(uri: "/metrics", method: .get)
  }
  let lines = scene.log.lines("metrics_scrape_refused").map {
    [$0["reason"]?.description ?? "-", $0["suppressed"]?.description ?? "-"]
  }
  #expect(lines == [["token_required", "0"], ["not_found", "0"], ["token_required", "2"]])
  #expect(!scene.log.everything.contains(scene.token))
}

/// One rendering answers every scrape within the cache interval; the next scrape after it sees the change.
@Test(.timeLimit(.minutes(1))) func theTextIsCachedForTheInterval() async throws {
  let scene = try Scene()
  var settings = ScrapeSettings()
  settings.cacheSeconds = 2
  scene.metrics.set(MetricCatalogue.rosterEpoch, to: 1)
  try await scene.application(settings: settings).test(.router) { client in
    func epoch() async throws -> String? {
      let answer = try await client.execute(uri: "/metrics", method: .get, headers: scene.authorized)
      return answer.text.split(separator: "\n").first { $0.hasPrefix("cerebryte_roster_epoch ") }.map(
        String.init)
    }
    let first = try await epoch()
    #expect(first == "cerebryte_roster_epoch 1")
    scene.metrics.set(MetricCatalogue.rosterEpoch, to: 2)
    scene.uptime.advance(by: .milliseconds(1_999))
    let cached = try await epoch()
    #expect(cached == "cerebryte_roster_epoch 1")
    scene.uptime.advance(by: .milliseconds(1))
    let renewed = try await epoch()
    #expect(renewed == "cerebryte_roster_epoch 2")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ScrapeSettings.settings.map(\.name))
func aListenerWithASettingOutOfRangeIsNotMade(name: String) throws {
  let scene = try Scene()
  let setting = try #require(ScrapeSettings.settings.first { $0.name == name })
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    var settings = ScrapeSettings()
    settings[keyPath: setting.keyPath] = value
    #expect(throws: ScrapeSettings.OutOfRange(name: name, value: value, range: setting.range)) {
      _ = try scene.application(settings: settings)
    }
  }
  var atBounds = ScrapeSettings()
  atBounds[keyPath: setting.keyPath] = setting.range.upperBound
  _ = try scene.application(settings: atBounds)
}

@Test(.timeLimit(.minutes(1))) func theSettingsDefaultsAreInTheirRanges() throws {
  try ScrapeSettings().validate()
  #expect(ScrapeSettings().cacheSeconds == 1)
  #expect(ScrapeSettings().values.allSatisfy { $0.value == $0.standard })
}

/// Run as the coordinator runs it, the listener binds the address it was given: it answers there, on the port it
/// reports, and not on the other family's loopback address. (HummingbirdTesting's live mode would bind its own.)
@Test(.timeLimit(.minutes(1))) func theListenerBindsTheIPv4LoopbackAddressItIsGiven() async throws {
  try await expectBound(to: "127.0.0.1", notTo: ipv6LoopbackIsAvailable ? "::1" : nil)
}

@Test(.timeLimit(.minutes(1)), .enabled(if: ipv6LoopbackIsAvailable))
func theListenerBindsTheIPv6LoopbackAddressItIsGiven() async throws {
  try await expectBound(to: "::1", notTo: "127.0.0.1")
}

private func expectBound(to host: String, notTo other: String?) async throws {
  let scene = try Scene()
  let reported = Mutex<Int?>(nil)
  let application = try scene.application(host: host) { port in reported.withLock { $0 = port } }
  let group = ServiceGroup(
    configuration: .init(services: [application], logger: Logger(label: "test")))
  try await withThrowingTaskGroup(of: Void.self) { tasks in
    tasks.addTask { try await group.run() }
    var failure: (any Error)?
    do {
      try await exercise(scene, reported: reported, host: host, other: other)
    } catch {
      failure = error
    }
    await group.triggerGracefulShutdown()
    try await tasks.waitForAll()
    if let failure { throw failure }
  }
}

/// Reaches the listener on `host` with and without the token, and checks `other` cannot reach it.
private func exercise(_ scene: Scene, reported: borrowing Mutex<Int?>, host: String, other: String?)
  async throws
{
  try await eventually { reported.withLock { $0 } != nil }
  let port = try #require(reported.withLock { $0 })
  let client = TestClient(host: host, port: port, configuration: .init(timeout: .seconds(20)))
  client.connect()
  let refused = try await client.get("/metrics")
  let served = try await client.get("/metrics", headers: scene.authorized)
  try await client.shutdown()
  #expect(refused.status == .unauthorized)
  #expect(served.status == .ok)
  guard let other else { return }
  let elsewhere = TestClient(host: other, port: port, configuration: .init(timeout: .seconds(20)))
  elsewhere.connect()
  await #expect(throws: (any Error).self) { _ = try await elsewhere.get("/metrics") }
  try? await elsewhere.shutdown()
}

/// Whether this host has an IPv6 loopback address to bind: some containers have none.
private let ipv6LoopbackIsAvailable: Bool = {
  #if canImport(Glibc)
    let stream = Int32(SOCK_STREAM.rawValue)
  #else
    let stream = SOCK_STREAM
  #endif
  let descriptor = socket(AF_INET6, stream, 0)
  guard descriptor >= 0 else { return false }
  defer { close(descriptor) }
  var address = sockaddr_in6()
  #if canImport(Darwin)
    address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
  #endif
  address.sin6_family = sa_family_t(AF_INET6)
  address.sin6_addr = in6addr_loopback
  return withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
    }
  }
}()
