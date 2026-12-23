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

/// Each listener's limit with its burst, and the reserve, add up: at the process's limit they fit, past it they do
/// not, and the refusal names every figure.
@Test(.timeLimit(.minutes(1))) func theListenersAndTheReserveMustFitTheDescriptorLimit() throws {
  try DescriptorBudget.check(apiAndScrape, reserved: 64, reserveSetting: "descriptors_reserved", limit: 206)
  let refusal = try #require(throws: DescriptorBudget.Exceeded.self) {
    try DescriptorBudget.check(apiAndScrape, reserved: 64, reserveSetting: "descriptors_reserved", limit: 205)
  }
  #expect(refusal.needed == 128 + 3 + 8 + 3 + 64)
  #expect(
    refusal.description
      == "the listeners' connection limits (connections_max 128, metrics_scrape_connections_max 8), with up to 3 "
      + "more connections each in a burst, and the descriptors reserved (descriptors_reserved 64) need 206 open "
      + "descriptors; this process may open 205 (RLIMIT_NOFILE). Lower them, or raise the process's limit: under "
      + "launchd, with SoftResourceLimits NumberOfFiles in its property list")
}

/// A fixed reserve, as the worker's, has no setting to name.
@Test(.timeLimit(.minutes(1))) func aFixedReserveIsNamedByItsCount() throws {
  let scrape = [DescriptorBudget.Listener(setting: "metrics_scrape_connections_max", maximum: 8)]
  try DescriptorBudget.check(scrape, reserved: 64, reserveSetting: nil, limit: 75)
  let refusal = try #require(throws: DescriptorBudget.Exceeded.self) {
    try DescriptorBudget.check(scrape, reserved: 64, reserveSetting: nil, limit: 74)
  }
  #expect(refusal.description.contains("the descriptors reserved (64 held back) need 75 open descriptors"))
}
