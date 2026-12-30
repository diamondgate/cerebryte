import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import Synchronization

/// What the gateway's model requests spend, as its metrics count it and its alerts raise it (docs/operations.md,
/// "Gateway metrics"), never by identity, route or model: each settlement, by its basis, with what it charged, what it
/// let go of its reservation and the tokens it journaled; each refusal by its budget; the journal's size and what it
/// let go; and the gateway's month against its budget. Each alert is raised once for its period or its condition,
/// held in memory, so a restart may raise it once more; a month's, only for a month later than the last it was raised
/// for, so a clock reset back into a month already passed raises none again.
final class ModelSpending: Sendable {
  /// The unpriced models an alert is raised for, at most, each once.
  static let unpricedModelsAlerted = 64

  private struct Raised {
    /// When the latest month `model_fleet_budget_reached` and `model_fleet_budget_threshold` were raised for ends.
    var reached: Int64?
    var threshold: Int64?
    /// The models `model_unpriced_model` was raised for.
    var unpriced: Set<String> = []
  }

  private let metrics: MetricRegistry
  private let alerts: AlertSink
  private let fleetLimit: UInt64?
  private let alertPercent: Int64
  private let raised = Mutex(Raised())

  init(metrics: MetricRegistry, alerts: AlertSink, settings: GatewaySettings) {
    self.metrics = metrics
    self.alerts = alerts
    fleetLimit = BudgetLimits(settings).fleetMonth
    alertPercent = settings.modelFleetBudgetAlertPercent
  }

  /// Counts a request settled by `settlement` as its journal row records it, `settled`; and raises
  /// `model_unpriced_model` for a model its route gives no price, `model`, a token or `unnamed`, the first time.
  func count(_ settlement: Settlement, _ settled: ModelUsageRows.Settled) {
    let basis = LabelValue(SettlementBasisLabel(settlement.basis))
    metrics.increment(MetricCatalog.modelSettlementsTotal, labels: [basis])
    metrics.increment(
      MetricCatalog.modelChargedMicrousdTotal, by: UInt64(clamping: settled.charged), labels: [basis])
    metrics.increment(
      MetricCatalog.modelReleasedMicrousdTotal, by: UInt64(clamping: settled.reservation - settled.charged))
    if let tokens = settled.tokens {
      let counts: [(TokenKindLabel, Int64)] = [
        (.input, tokens.input), (.output, tokens.output), (.cacheWrite, tokens.cacheWrite),
        (.cacheRead, tokens.cacheRead),
      ]
      for (kind, count) in counts {
        metrics.increment(
          MetricCatalog.modelTokensTotal, by: UInt64(clamping: count), labels: [LabelValue(kind)])
      }
    }
    guard let model = settlement.unpriced.map({ Token.isValid($0) ? $0 : "unnamed" }) else { return }
    metrics.increment(MetricCatalog.modelUnpricedRepliesTotal)
    let first = raised.withLock { raised in
      guard raised.unpriced.count < Self.unpricedModelsAlerted else { return false }
      return raised.unpriced.insert(model).inserted
    }
    if first { alerts.raise(.modelUnpricedModel, ["model": "\(model)"]) }
  }

  /// Counts the rows a start settled at their reservation, `settled`, ending what its last run left running: each
  /// charged its whole reservation, so none let go of any, and none journaled tokens.
  func count(_ settled: ModelUsageRows.SettledReserved) {
    guard settled.count > 0 else { return }
    let basis = LabelValue(SettlementBasisLabel.reservation)
    metrics.increment(MetricCatalog.modelSettlementsTotal, by: UInt64(settled.count), labels: [basis])
    metrics.increment(
      MetricCatalog.modelChargedMicrousdTotal, by: UInt64(clamping: settled.charged), labels: [basis])
  }

  /// Counts a start refused for `budget`, the one it names; when it does not fit the gateway's own month either,
  /// which resets at `fleetResetsAt`, named or not, raises `model_fleet_budget_reached` with its limit, once a month.
  func refused(_ budget: Budget, fleetResetsAt: Int64?) {
    metrics.increment(MetricCatalog.modelBudgetRefusalsTotal, labels: [LabelValue(BudgetLabel(budget))])
    guard let fleetResetsAt, once(\.reached, for: fleetResetsAt) else { return }
    alerts.raise(
      .modelFleetBudgetReached,
      [
        "budget": "\(Budget.fleetMonth.rawValue)",
        "limit_usd": "\(GatewaySettings.text(of: fleetLimit.map(Self.usd)))", "resets_at": "\(fleetResetsAt)",
      ])
  }

  /// Gauges the journal's `rows` and what the gateway's month of `period` counts, `spent`, against its budget, cleared
  /// when it is unlimited; and raises `model_fleet_budget_threshold` once a month, when it counts
  /// `model_fleet_budget_alert_percent` of its budget or more.
  func observe(rows: Int64, spent: Int64, in period: UsagePeriod) {
    metrics.set(MetricCatalog.modelUsageJournalRows, to: Double(rows))
    metrics.set(MetricCatalog.modelFleetMonthChargedMicrousd, to: Double(spent))
    guard let limit = fleetLimit else {
      metrics.clear(MetricCatalog.modelFleetMonthBudgetMicrousd)
      return
    }
    metrics.set(MetricCatalog.modelFleetMonthBudgetMicrousd, to: Double(limit))
    let reached =
      UInt64(max(0, spent)).multipliedFullWidth(by: 100)
      >= limit.multipliedFullWidth(by: UInt64(alertPercent))
    guard reached, once(\.threshold, for: period.monthEnds) else { return }
    alerts.raise(
      .modelFleetBudgetThreshold,
      [
        "percent": "\(alertPercent)", "charged": "\(spent)", "limit_usd": "\(Self.usd(limit))",
        "resets_at": "\(period.monthEnds)",
      ])
  }

  /// Counts journal rows let go.
  func pruned(_ count: Int) { metrics.increment(MetricCatalog.modelUsagePrunedTotal, by: UInt64(count)) }

  /// Whether the alert `raisedFor` remembers is raised for the period ending `ends`: the first time it is asked, and
  /// only when the period ends later than the last it was raised for.
  private func once(_ raisedFor: WritableKeyPath<Raised, Int64?> & Sendable, for ends: Int64) -> Bool {
    raised.withLock { raised in
      guard raised[keyPath: raisedFor].map({ ends > $0 }) ?? true else { return false }
      raised[keyPath: raisedFor] = ends
      return true
    }
  }

  private static func usd(_ microUSD: UInt64) -> Int64 { Int64(microUSD / 1_000_000) }
}

extension BudgetLabel {
  init(_ budget: Budget) {
    switch budget {
    case .deviceDay: self = .deviceDay
    case .deviceMonth: self = .deviceMonth
    case .fleetMonth: self = .fleetMonth
    }
  }
}

extension SettlementBasisLabel {
  init(_ basis: Settlement.Basis) {
    switch basis {
    case .usage: self = .usage
    case .reservation: self = .reservation
    case .none: self = .none
    }
  }
}
