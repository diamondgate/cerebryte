import CerebryteCoordinator
import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#endif

// The control API listener's connection limit, and the descriptors the coordinator holds back beside its listeners
// (docs/operations.md, "Connection limits").

/// The application is not made when its listeners' limits, each with its burst of 3, and the reserve could need
/// more descriptors than the process may open; each listener counts.
@Test(.timeLimit(.minutes(1))) func theApplicationIsNotMadeWhenItsListenersCouldOutgrowTheDescriptorLimit()
  throws
{
  let coordinator = try Coordinator()
  #expect {
    _ = try coordinator.application(descriptorLimit: 194)
  } throws: { error in
    (error as? DescriptorBudget.Exceeded)?.needed == 128 + 3 + 64
  }
  _ = try coordinator.application(descriptorLimit: 195)

  let state = try TemporaryDirectory()
  let scrape = ScrapeListener.Configuration(
    address: try ScrapeAddress(host: "127.0.0.1", port: 0),
    token: try ScrapeToken.loadOrCreate(inStateDirectory: state.path))
  func withScrape(descriptorLimit: Int64) throws {
    _ = try CoordinatorServer.makeApplication(
      queue: coordinator.queue, clockGuard: coordinator.clockGuard,
      alerts: alertSink(Logger(label: "test"), metrics: coordinator.queue.metrics),
      descriptorLimit: descriptorLimit,
      scrape: scrape)
  }
  #expect {
    try withScrape(descriptorLimit: 205)
  } throws: { error in
    (error as? DescriptorBudget.Exceeded)?.needed == 128 + 3 + 8 + 3 + 64
  }
  try withScrape(descriptorLimit: 206)
}

#if os(macOS)
  /// `serve` under a descriptor limit that its default listener and reserve could outgrow does not start, and says
  /// why.
  @Test(.timeLimit(.minutes(1))) func serveDoesNotStartWhenItsListenerCouldOutgrowItsDescriptorLimit()
    async throws
  {
    let process = try launchServe([], descriptorLimit: 194)
    let ended = try await #require(throws: LaunchedExecutable.Ended.self) {
      try await process.lines { _ in false }
    }
    #expect(ended.status != 0)
    #expect(ended.output.contains("need 195 open descriptors; this process may open 194 (RLIMIT_NOFILE)"))
  }
#endif
