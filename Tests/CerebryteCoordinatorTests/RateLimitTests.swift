import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// Each identity's request and handshake budgets (docs/operations.md, "Rate limits"): their arithmetic, the memory
// they take, what a refusal is counted, logged and raised as, and that only an authenticated identity is charged.

/// Monotonic time a test moves by hand.
private final class Elapsed: Sendable {
  private let now = Mutex(Duration.zero)

  var read: @Sendable () -> Duration { { self.now.withLock { $0 } } }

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

/// Asking the wait to spend answers what a spend would, and spends nothing: through spends, refusals, refills, other
/// identities and the cap, a budget asked before each spend spends as one never asked.
@Test(.timeLimit(.minutes(1))) func theWaitToSpendIsWhatASpendAnswersAndSpendsNothing() {
  var asked = IdentityBudgets(perMinute: 3, identities: 2)
  var never = IdentityBudgets(perMinute: 3, identities: 2)
  let steps: [(String, Duration)] = [
    ("a", .zero), ("a", .zero), ("a", .zero), ("a", .zero), ("a", .seconds(10)), ("a", .seconds(20)),
    ("b", .seconds(20)), ("c", .seconds(20)), ("a", .seconds(21)), ("c", .seconds(21)), ("a", .seconds(200)),
  ]
  for (identity, at) in steps {
    let wait = asked.wait(toSpend: identity, at: at)
    for _ in 0..<3 { #expect(asked.wait(toSpend: identity, at: at) == wait) }
    #expect(asked.spend(identity, at: at) == wait, "\(identity) \(at)")
    #expect(never.spend(identity, at: at) == wait, "\(identity) \(at)")
  }
  #expect(asked.held == never.held)
}

/// However many identities are charged, no more budgets are kept than the cap.
@Test(.timeLimit(.minutes(1))) func manyIdentitiesKeepNoMoreBudgetsThanTheCap() {
  var budgets = IdentityBudgets(perMinute: 60)
  for index in 0..<(IdentityBudgets.identities + 64) { _ = budgets.spend("identity-\(index)", at: .zero) }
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
  let cores = Int64(ProcessInfo.processInfo.activeProcessorCount)
  #expect(
    [defaults.requestsPerMinute, defaults.handshakesPerMinute, defaults.verificationsMaximum] == [
      600, 12, min(256, 2 * cores),
    ])
  #expect(
    RateLimitSettings.settings.map(\.name) == [
      "rate_limit_requests_per_minute", "rate_limit_handshakes_per_minute", "verifications_max",
    ])
  #expect(RateLimitSettings.settings.map(\.range) == [60...6_000, 2...120, 1...256])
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

// MARK: The handshake budget

private func store(
  _ scene: SessionScene, _ settings: SessionSettings = SessionSettings(), limits: RateLimits, log: CapturedLog
) -> SessionStore {
  let roster = scene.roster
  let logger = Logger(label: "test") { _ in log }
  let instruments = sessionInstruments(logger)
  return SessionStore(
    settings: settings, clock: scene.clock, signingClock: scene.clock, roster: { roster.current },
    replayStore: InMemoryReplayStore(), metrics: instruments.metrics, alerts: instruments.alerts,
    logger: logger, frameFreshness: JobObjects.heartbeatFreshness, rateLimits: limits)
}

/// A hello over its signer's handshake budget is refused once its signatures verified, and makes no session: nothing
/// is held for it and none of its signer's sessions is ended to make room.
@Test(.timeLimit(.minutes(1))) func aHelloOverItsBudgetIsRefusedAndMakesNoSession() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.handshakesPerMinute = 2
  let (limits, _) = limits(settings, elapsed: Elapsed(), log: log)
  var sessionSettings = SessionSettings()
  sessionSettings.perIdentity = 2
  let sessions = store(scene, sessionSettings, limits: limits, log: log)
  for _ in 0..<2 { _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct) }
  #expect(throws: SessionRefusal.rateLimited(retryAfterSeconds: 30)) {
    try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
  }
  #expect(log.closeReasons.isEmpty)
  #expect(sessions.metrics.value(MetricCatalog.handshakesTotal, ["result": "refused"]) == 1)
  #expect(log.lines("rate_limited").first?["scope"]?.description == "handshake")
  // Another identity's budget is its own.
  _ = try sessions.open(try scene.initiator(as: Fleet.agent).hello, as: scene.identity, from: .direct)
}

/// A hello whose signature does not verify charges nobody, whoever its header names, so a stranger cannot spend an
/// identity's budget.
@Test(.timeLimit(.minutes(1))) func aHelloThatDoesNotVerifyChargesNothing() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.handshakesPerMinute = 2
  let (limits, metrics) = limits(settings, elapsed: Elapsed(), log: log)
  let sessions = store(scene, limits: limits, log: log)
  for _ in 0..<10 {
    var forged = try scene.initiator().hello
    forged[forged.count - 1] ^= 1
    #expect(throws: SessionRefusal.handshake(.object(.invalidSignature))) {
      try sessions.open(forged, as: scene.identity, from: .direct)
    }
  }
  for _ in 0..<2 { _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct) }
  #expect(metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "handshake"]) == nil)
}

/// A copy of a hello is refused as a replay before it is charged: one hello is charged once, however often it is
/// sent, so a copy seen on the network cannot spend its signer's budget.
@Test(.timeLimit(.minutes(1))) func aCopyOfAHelloChargesNothing() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.handshakesPerMinute = 2
  let (limits, _) = limits(settings, elapsed: Elapsed(), log: log)
  let sessions = store(scene, limits: limits, log: log)
  let hello = try scene.initiator().hello
  _ = try sessions.open(hello, as: scene.identity, from: .direct)
  for _ in 0..<10 {
    #expect(throws: SessionRefusal.handshake(.object(.replayed))) {
      try sessions.open(hello, as: scene.identity, from: .direct)
    }
  }
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
}

/// A hello is charged only once it is within the session limits: one refused for capacity spends nothing of its
/// signer's budget, so a client backing off from a full coordinator is not then refused for its budget.
@Test(.timeLimit(.minutes(1))) func aHelloRefusedForCapacityChargesNothing() throws {
  let scene = try SessionScene()
  let log = CapturedLog()
  let elapsed = Elapsed()
  var settings = RateLimitSettings()
  settings.handshakesPerMinute = 9
  let (limits, metrics) = limits(settings, elapsed: elapsed, log: log)
  var sessionSettings = SessionSettings()
  sessionSettings.pending = 8
  sessionSettings.perIdentity = 16
  sessionSettings.pendingSeconds = 5
  let sessions = store(scene, sessionSettings, limits: limits, log: log)
  for _ in 0..<8 { _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct) }
  for _ in 0..<3 {
    #expect(throws: SessionRefusal.capacity) {
      try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
    }
  }
  #expect(metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "handshake"]) == nil)
  // The pending sessions expire; eight hellos are spent, and six seconds give back most of a ninth.
  scene.clock.advance(by: 6)
  elapsed.advance(by: .seconds(6))
  _ = try sessions.open(try scene.initiator().hello, as: scene.identity, from: .direct)
}

// MARK: The cap on verifications

/// A check over the cap takes no slot; every refusal is counted by operation, and logged at most once a minute per
/// operation with the count not logged since. A slot given back is taken again.
@Test(.timeLimit(.minutes(1))) func aCheckOverTheCapIsRefusedCountedAndLoggedOncePerMinute() {
  let elapsed = Elapsed()
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry.forTests()
  let slots = VerificationSlots(maximum: 2, elapsed: elapsed.read, metrics: metrics, logger: logger)
  #expect(slots.take(.openSession))
  #expect(slots.take(.readDirectory))
  var ran = false
  #expect(slots.run(.openSession) { ran = true } == nil)
  #expect(!ran)
  #expect(!slots.take(.openSession))
  #expect(!slots.take(.readDirectory))
  elapsed.advance(by: .seconds(60))
  #expect(!slots.take(.openSession))
  #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": "openSession"]) == 3)
  #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": "readDirectory"]) == 1)
  let lines = log.lines("verification_busy")
  #expect(lines.map { $0["operation"]?.description } == ["openSession", "readDirectory", "openSession"])
  #expect(lines.map { $0["suppressed"]?.description } == ["0", "0", "1"])
  #expect(lines.map { $0["verifications_max"]?.description } == ["2", "2", "2"])
  slots.give()
  #expect(slots.run(.openSession) { true } == true)
  #expect(slots.take(.openSession))
  #expect(!slots.take(.openSession))
}
