import CerebryteCoordinator
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteScrape

// The coordinator listens on loopback only, until it has a direct listener (docs/operations.md).

@Test(.timeLimit(.minutes(1)))
func onlyALiteralLoopbackAddressIsLoopback() {
  for host in ["127.0.0.1", "127.255.255.254", "127.0.0.0", "127.1.2.3", "::1"] {
    #expect(CoordinatorServer.isLoopback(host), "\(host)")
  }
  for host in [
    "0.0.0.0", "::", "192.168.1.10", "10.0.0.1", "128.0.0.1", "126.0.0.1", "localhost", "", "127.0.0",
    "127.0.0.1.1", "127.0.0.256", "127.0.0.01", "127.0.0.-1", "127.0.0.+1", "127.0.0.1 ", " 127.0.0.1",
    "0x7f.0.0.1", "2130706433", "[::1]", "::ffff:127.0.0.1", "0:0:0:0:0:0:0:1", "127.0.0.1%lo0", "::1%lo0",
    "127.0.0.١",
  ] {
    #expect(!CoordinatorServer.isLoopback(host), "\(host)")
  }
}

@Test(.timeLimit(.minutes(1)))
func theApplicationIsNotMadeForAnAddressOffLoopback() throws {
  let coordinator = try Coordinator()
  #expect(throws: CoordinatorServer.NonLoopbackHost(host: "0.0.0.0")) {
    _ = try coordinator.application(.init(host: "0.0.0.0"))
  }
  _ = try coordinator.application(.init(host: "::1"))
}

/// The scrape listener is a listener of its own: the API's never serves the scrape, whatever a request presents, and
/// the scrape's serves nothing of the API.
@Test(.timeLimit(.minutes(1)))
func theScrapeAndTheAPIAreServedOnlyOnTheirOwnListeners() async throws {
  let coordinator = try Coordinator()
  let state = try TemporaryDirectory()
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  let bearer: HTTPFields = [
    .authorization:
      "Bearer \(try String(contentsOfFile: ScrapeToken.path(inStateDirectory: state.path), encoding: .utf8))"
  ]
  let scrapePort = Mutex<Int?>(nil)
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, alerts: alertSink(Logger(label: "test"), metrics: coordinator.queue.metrics),
    configuration: .init(port: 0),
    scrape: .init(address: try ScrapeAddress(host: "127.0.0.1", port: 0), token: token),
    onScrapeListening: { port in scrapePort.withLock { $0 = port } })
  try await application.test(.live) { api in
    // The API's GET /metrics is the session read: no session, no answer, token or not.
    let onAPI = try await api.execute(uri: "/metrics", method: .get, headers: bearer)
    #expect(onAPI.status == .unauthorized)
    #expect(onAPI.problem?.reason == "session_required")
    #expect(try await api.execute(uri: "/health", method: .get).status == .ok)

    try await eventually { scrapePort.withLock { $0 } != nil }
    let port = try #require(scrapePort.withLock { $0 })
    #expect(port != api.port)
    let scrape = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    scrape.connect()
    let served = try await scrape.get("/metrics", headers: bearer)
    let refusedWithout = try await scrape.get("/metrics")
    var paths: [String: HTTPResponse.Status] = [:]
    for path in ["/health", "/jobs", "/metrics/text", "/sessions/responder", "/scheduling/tuning"] {
      paths[path] = try await scrape.get(path, headers: bearer).status
    }
    try await scrape.shutdown()
    #expect(served.status == .ok)
    #expect(served.headers[.contentType] == "text/plain; version=0.0.4")
    let text = served.body.map { String(buffer: $0) } ?? ""
    #expect(text.contains("# TYPE cerebryte_start_time_seconds gauge\n"))
    #expect(refusedWithout.status == .unauthorized)
    #expect(paths.values.allSatisfy { $0 == .notFound }, "\(paths)")
  }
}
