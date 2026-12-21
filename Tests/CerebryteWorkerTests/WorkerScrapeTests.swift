import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteScrape
@testable import CerebryteWorker

// The worker's scrape listener: the coordinator's, run by the worker over its own registry (docs/operations.md,
// "Scraping the metrics"). These start real listeners, so they run with the other real-process tests.

/// The worker's text, to a caller with the token and to no other, while the coordinator never answers: every series carries the
/// node's id, and the scrape is counted like any other.
@Test(.timeLimit(.minutes(1))) func theWorkerServesItsMetricsWhileTheCoordinatorIsUnreachable() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let (token, bearer) = try scrapeToken(in: setup.stateDirectory.path)
  let port = Mutex<Int?>(nil)
  let running = Task {
    try await engine.run(
      scrape: .init(address: try ScrapeAddress(host: "127.0.0.1", port: 0), token: token),
      onScrapeListening: { bound in port.withLock { $0 = bound } })
  }
  try await eventually { port.withLock { $0 } != nil }
  let client = TestClient(
    host: "127.0.0.1", port: try #require(port.withLock { $0 }), configuration: .init(timeout: .seconds(20)))
  client.connect()
  let refused = try await client.get("/metrics")
  let mismatched = try await client.get(
    "/metrics", headers: [.authorization: "Bearer " + String(repeating: "0", count: 64)])
  let served = try await client.get("/metrics", headers: bearer)
  try await client.shutdown()
  // Nothing the coordinator was sent has been answered.
  #expect(setup.transport.hasPending)
  running.cancel()
  try await running.value

  #expect(refused.status == .unauthorized)
  #expect(mismatched.status == .unauthorized)
  #expect(served.status == .ok)
  let text = served.body.map { String(buffer: $0) } ?? ""
  #expect(
    text.contains("cerebryte_worker_capacity_memory_bytes{node=\"mac-1\"} \(setup.capacity.memoryBytes)\n"))
  #expect(text.contains("cerebryte_metrics_scrapes_total{node=\"mac-1\",result=\"token_required\"} 1\n"))
  #expect(text.contains("cerebryte_metrics_scrapes_total{node=\"mac-1\",result=\"token_mismatch\"} 1\n"))
  #expect(
    text.split(separator: "\n").filter { !$0.hasPrefix("#") }.allSatisfy { $0.contains("node=\"mac-1\"") })
}

/// A listener that cannot bind its address stops the worker, as a coordinator's does: a configured scrape that
/// never answers would go unnoticed.
@Test(.timeLimit(.minutes(1))) func aScrapeListenerThatCannotBindStopsTheWorker() async throws {
  let setup = try EngineSetup()
  let (token, _) = try scrapeToken(in: setup.stateDirectory.path)
  let first = try setup.engine()
  let port = Mutex<Int?>(nil)
  let holding = Task {
    try await first.run(
      scrape: .init(address: try ScrapeAddress(host: "127.0.0.1", port: 0), token: token),
      onScrapeListening: { bound in port.withLock { $0 = bound } })
  }
  try await eventually { port.withLock { $0 } != nil }
  let taken = try #require(port.withLock { $0 })

  let second = try EngineSetup(stateDirectory: setup.stateDirectory).engine()
  await #expect {
    try await second.run(
      scrape: .init(address: try ScrapeAddress(host: "127.0.0.1", port: taken), token: token))
  } throws: { error in
    guard case .scrapeListenerFailed = error as? WorkerStartError else { return false }
    return true
  }
  holding.cancel()
  try await holding.value
}

/// The token file in `directory`, made now, and the header that presents it.
private func scrapeToken(in directory: String) throws -> (ScrapeToken, HTTPFields) {
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: directory)
  let text = try String(contentsOfFile: ScrapeToken.path(inStateDirectory: directory), encoding: .utf8)
  return (token, [.authorization: "Bearer \(text)"])
}
