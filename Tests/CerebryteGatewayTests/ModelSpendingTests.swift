import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

// What the gateway's model requests spend, as its metrics count it and its alerts raise it (docs/operations.md,
// "Gateway metrics" and "Alerts"): never by identity, route or model, and each alert once for its period or its
// condition.

/// A spending count with these settings, its registry and the log its alerts are raised to.
private struct Counted {
  let metrics = MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0)
  let log = CapturedLog()
  let spending: ModelSpending

  init(fleet: Int64? = 100, percent: Int64 = 80) {
    var settings = GatewaySettings()
    settings.modelBudgetFleetMonthlyUSD = fleet
    settings.modelFleetBudgetAlertPercent = percent
    spending = ModelSpending(
      metrics: metrics,
      alerts: AlertSink(metrics: metrics, clock: ManualClock(Fleet.start), logger: log.logger),
      settings: settings)
  }

  /// How often `alert` was raised, as the alerts counter counts it and as the log holds it.
  func raised(_ alert: AlertLabel) -> [Int] {
    [
      Int(metrics.value(MetricCatalog.alertsTotal, ["alert": alert.rawValue]) ?? 0),
      log.entries(alert.rawValue).filter { $0.metadata["alert"] == "true" }.count,
    ]
  }
}

/// January 2027 and February.
private let january = UsagePeriod(at: Fleet.start)
private let february = UsagePeriod(at: january.monthEnds)

/// The gateway's budget alert is raised once a month, the first time a start does not fit its month, whichever budget
/// the refusal names, with its limit in whole USD and when it resets; every refusal is counted by the budget it
/// names, and one that fits the gateway's month raises none.
@Test(.timeLimit(.minutes(1))) func theFleetBudgetAlertIsRaisedOnceAMonth() {
  let counted = Counted()
  counted.spending.refused(.deviceDay, fleetResetsAt: nil)
  counted.spending.refused(.deviceMonth, fleetResetsAt: nil)
  #expect(counted.raised(.modelFleetBudgetReached) == [0, 0])
  for _ in 0..<3 { counted.spending.refused(.fleetMonth, fleetResetsAt: january.monthEnds) }
  counted.spending.refused(.deviceMonth, fleetResetsAt: january.monthEnds)
  #expect(counted.raised(.modelFleetBudgetReached) == [1, 1])
  let raised = counted.log.entries(AlertLabel.modelFleetBudgetReached.rawValue).first
  #expect(raised?.level == .warning)
  #expect(raised?.metadata["budget"] == "fleet_month")
  #expect(raised?.metadata["limit_usd"] == "100")
  #expect(raised?.metadata["resets_at"] == "\(january.monthEnds)")
  counted.spending.refused(.deviceMonth, fleetResetsAt: february.monthEnds)
  #expect(counted.raised(.modelFleetBudgetReached) == [2, 2])
  #expect(
    counted.log.entries(AlertLabel.modelFleetBudgetReached.rawValue).last?.metadata["budget"] == "fleet_month"
  )
  #expect(
    counted.metrics.series(MetricCatalog.modelBudgetRefusalsTotal) == [
      ["budget": "fleet_month"]: 3, ["budget": "device_day"]: 1, ["budget": "device_month"]: 3,
    ])
}

/// The threshold alert is raised once a month, the first time the gateway's month counts the setting's percent of
/// its budget or more, and never below it or for an unlimited budget.
@Test(.timeLimit(.minutes(1))) func theThresholdAlertIsRaisedOnceAMonthAtItsPercent() {
  let counted = Counted(fleet: 100, percent: 80)
  counted.spending.observe(rows: 1, spent: 79_999_999, in: january)
  #expect(counted.raised(.modelFleetBudgetThreshold) == [0, 0])
  counted.spending.observe(rows: 1, spent: 80_000_000, in: january)
  #expect(counted.raised(.modelFleetBudgetThreshold) == [1, 1])
  let raised = counted.log.entries(AlertLabel.modelFleetBudgetThreshold.rawValue).first
  #expect(raised?.metadata["percent"] == "80")
  #expect(raised?.metadata["charged"] == "80000000")
  #expect(raised?.metadata["limit_usd"] == "100")
  #expect(raised?.metadata["resets_at"] == "\(january.monthEnds)")
  counted.spending.observe(rows: 1, spent: 100_000_000, in: january)
  #expect(counted.raised(.modelFleetBudgetThreshold) == [1, 1])
  counted.spending.observe(rows: 1, spent: 0, in: february)
  counted.spending.observe(rows: 1, spent: 80_000_000, in: february)
  #expect(counted.raised(.modelFleetBudgetThreshold) == [2, 2])
  let whole = Counted(fleet: 1, percent: 100)
  whole.spending.observe(rows: 1, spent: 999_999, in: january)
  whole.spending.observe(rows: 1, spent: 1_000_000, in: january)
  #expect(whole.raised(.modelFleetBudgetThreshold) == [1, 1])
  let unlimited = Counted(fleet: nil)
  unlimited.spending.observe(rows: 1, spent: .max, in: january)
  #expect(unlimited.raised(.modelFleetBudgetThreshold) == [0, 0])
}

/// A clock reset that takes guarded time back into a month already passed raises neither month alert again: each is
/// raised only for a month later than the last it was raised for, so the month after raises it once more.
@Test(.timeLimit(.minutes(1))) func aMonthAlertIsNotRaisedAgainForAnEarlierMonth() {
  let counted = Counted(fleet: 100, percent: 80)
  let march = UsagePeriod(at: february.monthEnds)
  for period in [january, february, january, february, march] {
    counted.spending.observe(rows: 1, spent: 80_000_000, in: period)
    counted.spending.refused(.fleetMonth, fleetResetsAt: period.monthEnds)
  }
  #expect(counted.raised(.modelFleetBudgetThreshold) == [3, 3])
  #expect(counted.raised(.modelFleetBudgetReached) == [3, 3])
  #expect(
    counted.log.entries(AlertLabel.modelFleetBudgetReached.rawValue).map { $0.metadata["resets_at"] } == [
      "\(january.monthEnds)", "\(february.monthEnds)", "\(march.monthEnds)",
    ])
}

/// The journal's gauges are what it holds now: its rows, what the gateway's month counts and its budget, which is
/// cleared when it is unlimited, a value left from before included.
@Test(.timeLimit(.minutes(1))) func theJournalsGaugesAreWhatItHolds() {
  let counted = Counted(fleet: 300)
  counted.spending.observe(rows: 7, spent: 123, in: january)
  #expect(counted.metrics.value(MetricCatalog.modelUsageJournalRows) == 7)
  #expect(counted.metrics.value(MetricCatalog.modelFleetMonthChargedMicrousd) == 123)
  #expect(counted.metrics.value(MetricCatalog.modelFleetMonthBudgetMicrousd) == 300_000_000)
  let unlimited = Counted(fleet: nil)
  unlimited.metrics.set(MetricCatalog.modelFleetMonthBudgetMicrousd, to: 1)
  unlimited.spending.observe(rows: 0, spent: 0, in: january)
  #expect(unlimited.metrics.series(MetricCatalog.modelFleetMonthBudgetMicrousd).isEmpty)
  #expect(unlimited.metrics.value(MetricCatalog.modelFleetMonthChargedMicrousd) == 0)
}

/// The unpriced alert is raised once for each model, a name that is no token as `unnamed`, and for at most 64
/// models; each such reply is counted.
@Test(.timeLimit(.minutes(1))) func theUnpricedAlertIsRaisedOnceForEachModel() {
  let counted = Counted()
  func unpriced(_ model: String) -> Settlement {
    Settlement(
      end: .completed, status: 200, dispatched: true,
      charge: .unpriced(
        model: model, usage: ReportedUsage(model: model, tokens: TokenCounts(input: 1, output: 1))))
  }
  let settled = ModelUsageRows.Settled(charged: 10, reservation: 10, tokens: TokenCounts(input: 1, output: 1))
  for model in ["model-other", "model-other", "not a token", ""] {
    counted.spending.count(unpriced(model), settled)
  }
  #expect(counted.raised(.modelUnpricedModel) == [2, 2])
  #expect(
    counted.log.entries(AlertLabel.modelUnpricedModel.rawValue).map { $0.metadata["model"]?.description } == [
      "model-other", "unnamed",
    ])
  for index in 0..<(ModelSpending.unpricedModelsAlerted + 5) {
    counted.spending.count(unpriced("model-\(index)"), settled)
  }
  #expect(counted.raised(.modelUnpricedModel) == [64, 64])
  #expect(counted.metrics.value(MetricCatalog.modelUnpricedRepliesTotal) == Double(4 + 69))
}
