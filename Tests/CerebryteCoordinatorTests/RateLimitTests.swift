import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator

// Each identity's request and handshake budgets (docs/operations.md, "Rate limits"): their arithmetic, the memory
// they take, what a refusal is counted, logged and raised as, and that only an authenticated identity is charged.

/// Monotonic time a test moves by hand.
private final class Elapsed: Sendable {
  private let now = Mutex(Duration.zero)

  var read: @Sendable () -> Duration { { [now] in now.withLock { $0 } } }

  func advance(by duration: Duration) { now.withLock { $0 += duration } }
}

// MARK: Budgets

@Test(.timeLimit(.minutes(1))) func aBudgetTakesItsMinutesWorthAtOnceAndNoMore() {
  var budgets = IdentityBudgets(perMinute: 60)
  for _ in 0..<60 { #expect(budgets.spend("a", at: .zero) == nil) }
  #expect(budgets.spend("a", at: .zero) == .seconds(1))
  #expect(budgets.spend("a", at: .milliseconds(400)) == .milliseconds(600))
}

/// A budget refills at its rate per minute, a refused spend takes nothing, and a budget left alone a minute is whole
/// again, never more.
@Test(.timeLimit(.minutes(1))) func aBudgetRefillsAtItsRate() {
  var budgets = IdentityBudgets(perMinute: 600)
  for _ in 0..<600 { #expect(budgets.spend("a", at: .zero) == nil) }
  for _ in 0..<5 { #expect(budgets.spend("a", at: .milliseconds(50)) == .milliseconds(50)) }
  #expect(budgets.spend("a", at: .milliseconds(100)) == nil)
  #expect(budgets.spend("a", at: .milliseconds(100)) == .milliseconds(100))
  let later = Duration.seconds(600)
  for _ in 0..<600 { #expect(budgets.spend("a", at: later) == nil) }
  #expect(budgets.spend("a", at: later) != nil)
}

@Test(.timeLimit(.minutes(1))) func eachIdentityHasABudgetOfItsOwn() {
  var budgets = IdentityBudgets(perMinute: 2)
  #expect(budgets.spend("a", at: .zero) == nil)
  #expect(budgets.spend("a", at: .zero) == nil)
  #expect(budgets.spend("a", at: .zero) == .seconds(30))
  #expect(budgets.spend("b", at: .zero) == nil)
}

/// The budgets kept are capped. A budget whole again is the same as none kept, so it is dropped first; past that, a
/// new identity ends the budget nearest whole, which loses the least of what was spent.
@Test(.timeLimit(.minutes(1))) func theBudgetsKeptAreCappedAndTheOneNearestWholeEndsFirst() {
  var budgets = IdentityBudgets(perMinute: 60, identities: 3)
  #expect(budgets.spend("a", at: .zero) == nil)
  for _ in 0..<60 { #expect(budgets.spend("b", at: .zero) == nil) }
  for _ in 0..<60 { #expect(budgets.spend("c", at: .zero) == nil) }
  #expect(budgets.spend("d", at: .zero) == nil)
  #expect(budgets.held == 3)
  // `a` spent least, so it went; the others are still spent.
  #expect(budgets.spend("b", at: .zero) != nil)
  #expect(budgets.spend("c", at: .zero) != nil)
  for _ in 0..<59 { #expect(budgets.spend("a", at: .zero) == nil) }
  #expect(budgets.held == 3)
  // A minute on, every budget is whole: all are dropped for the next.
  #expect(budgets.spend("e", at: .seconds(61)) == nil)
  #expect(budgets.held == 1)
}

/// However many identities are charged, no more budgets are kept than the cap.
@Test(.timeLimit(.minutes(1))) func manyIdentitiesKeepNoMoreBudgetsThanTheCap() {
  var budgets = IdentityBudgets(perMinute: 60)
  for index in 0...(IdentityBudgets.identities * 2) { _ = budgets.spend("identity-\(index)", at: .zero) }
  #expect(budgets.held == IdentityBudgets.identities)
}

@Test(.timeLimit(.minutes(1))) func aWaitIsAskedForInWholeSecondsRoundedUp() {
  #expect(RateLimits.retryAfterSeconds(.milliseconds(1)) == 1)
  #expect(RateLimits.retryAfterSeconds(.seconds(1)) == 1)
  #expect(RateLimits.retryAfterSeconds(.milliseconds(4_100)) == 5)
  #expect(RateLimits.retryAfterSeconds(.zero) == 1)
}

// MARK: Settings

@Test(.timeLimit(.minutes(1))) func theRateLimitSettingsHaveTheirDecidedDefaultsAndRanges() throws {
  let defaults = RateLimitSettings()
  #expect([defaults.requestsPerMinute, defaults.handshakesPerMinute] == [600, 12])
  #expect(
    RateLimitSettings.settings.map(\.name) == [
      "rate_limit_requests_per_minute", "rate_limit_handshakes_per_minute",
    ])
  #expect(RateLimitSettings.settings.map(\.range) == [60...6_000, 2...120])
  try defaults.validate()
}

@Test(.timeLimit(.minutes(1)), arguments: RateLimitSettings.settings)
func aRateLimitSettingOutOfRangeIsRefused(setting: RateLimitSettings.Setting) throws {
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    var settings = RateLimitSettings()
    settings[keyPath: setting.keyPath] = value
    try settings.validate()
  }
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    var settings = RateLimitSettings()
    settings[keyPath: setting.keyPath] = value
    #expect(throws: RateLimitSettings.OutOfRange(name: setting.name, value: value, range: setting.range)) {
      try settings.validate()
    }
  }
}

// MARK: Refusals

private func limits(
  _ settings: RateLimitSettings = RateLimitSettings(), elapsed: Elapsed, log: CapturedLog
) -> (RateLimits, MetricRegistry) {
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  return (
    RateLimits(
      settings: settings, elapsed: elapsed.read, metrics: instruments.metrics, alerts: instruments.alerts,
      logger: logger),
    instruments.metrics
  )
}

private func alerts(_ log: CapturedLog, _ token: String) -> [Logger.Metadata] {
  log.lines(token).filter { $0["alert"]?.description == "true" }
}

/// Every refusal is counted by scope; the line and the alert come once per minute, for the line per identity and
/// scope, for the alert per identity, with the count of those not logged or raised since.
@Test(.timeLimit(.minutes(1))) func aRefusalIsCountedAndLoggedAndRaisedOncePerMinute() {
  let elapsed = Elapsed()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.requestsPerMinute = 60
  settings.handshakesPerMinute = 2
  let (limits, metrics) = limits(settings, elapsed: elapsed, log: log)
  for _ in 0..<60 { #expect(limits.charge(.request, to: Fleet.laptop) == nil) }
  for _ in 0..<3 { #expect(limits.charge(.request, to: Fleet.laptop) == 1) }
  #expect(limits.charge(.handshake, to: Fleet.laptop) == nil)
  #expect(limits.charge(.handshake, to: Fleet.laptop) == nil)
  #expect(limits.charge(.handshake, to: Fleet.laptop) == 30)
  #expect(metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "request"]) == 3)
  #expect(metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "handshake"]) == 1)
  let lines = log.lines("rate_limited")
  #expect(lines.map { $0["scope"]?.description } == ["request", "handshake"])
  #expect(lines.map { $0["peer"]?.description } == [Fleet.laptop, Fleet.laptop])
  #expect(lines.map { $0["retry_after_seconds"]?.description } == ["1", "30"])
  #expect(lines.map { $0["suppressed"]?.description } == ["0", "0"])
  let raised = alerts(log, "identity_rate_limited")
  #expect(raised.map { $0["peer"]?.description } == [Fleet.laptop])
  #expect(raised.map { $0["scope"]?.description } == ["request"])

  elapsed.advance(by: .seconds(60))
  for _ in 0..<60 { #expect(limits.charge(.request, to: Fleet.laptop) == nil) }
  #expect(limits.charge(.request, to: Fleet.laptop) == 1)
  #expect(log.lines("rate_limited").last?["suppressed"]?.description == "2")
  #expect(alerts(log, "identity_rate_limited").last?["suppressed"]?.description == "3")
  #expect(alerts(log, "identity_rate_limited").count == 2)
}
