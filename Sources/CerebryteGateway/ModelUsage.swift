import CerebryteProtocol
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// What `getModelUsage` asks of the usage journal (docs/spec/gateway.md, "Reading the journal"): one identity's
/// requests or the whole gateway's, from one UTC day to another, both counted.
struct UsageQuery: Equatable, Sendable {
  enum Scope: Equatable, Sendable {
    /// The requests one identity signed, by its roster id.
    case identity(String)
    /// Every request of the gateway.
    case fleet
  }

  /// The most days a query spans.
  static let maximumDays: Int64 = 400

  let scope: Scope
  /// The first and last day, `YYYY-MM-DD`.
  let from: String
  let to: String

  /// The query the operation's parameters give for `peer` at `now`: `identity` or `fleet`, `identity` when none is
  /// given; the identity named, the peer's own when none is; and the days, `from` no later than `to`, spanning at
  /// most ``maximumDays``, both counted, from the first day of the UTC month of `now` and to its day when either is
  /// not given. Refused `invalid_query`, with what it breaks, otherwise: a fleet query names no identity.
  init(
    scope: String?, identity: String?, from: String?, to: String?, peer: String, at now: Int64
  ) throws(GatewayProblem) {
    switch (scope ?? "identity", identity) {
    case ("identity", nil): self.scope = .identity(peer)
    case ("identity", let identity?):
      guard Token.isValid(identity) else { throw .invalidQuery(detail: "identity must be a roster id") }
      self.scope = .identity(identity)
    case ("fleet", nil): self.scope = .fleet
    case ("fleet", _): throw .invalidQuery(detail: "a fleet query names no identity")
    default: throw .invalidQuery(detail: "scope must be identity or fleet")
    }
    let period = UsagePeriod(at: now)
    let (from, to) = (from ?? period.month + "-01", to ?? period.day)
    guard let first = UsagePeriod.start(ofDay: from), let last = UsagePeriod.start(ofDay: to) else {
      throw .invalidQuery(detail: "from and to must be UTC days, YYYY-MM-DD")
    }
    guard first <= last, (last - first) / 86_400 < Self.maximumDays else {
      throw .invalidQuery(
        detail: "from must be no later than to, spanning at most \(Self.maximumDays) days, both counted")
    }
    (self.from, self.to) = (from, to)
  }

  /// Whether the requests read are `peer`'s own: never for the fleet's.
  func isOwn(by peer: String) -> Bool { scope == .identity(peer) }
}

/// Each identity's usage reads a minute, `model_usage_reads_per_minute`, a minute's worth at once, so no identity
/// has the gateway sum windows of its journal without pause. In memory only, so a restart makes them whole again.
final class UsageReads: Sendable {
  private let reads: Mutex<IdentityBudgets>
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration
  private let logger: Logger
  private let lines = Mutex(RecentLines())

  init(perMinute: Int64, elapsed: @escaping @Sendable () -> Duration, logger: Logger) {
    reads = Mutex(IdentityBudgets(perMinute: perMinute))
    self.elapsed = elapsed
    self.logger = logger
  }

  /// Spends one of `peer`'s reads; when it has none left, spends nothing and answers its refusal, with the whole
  /// seconds until it has one, logged `model_usage_reads_rate_limited` at most once a minute for each identity.
  /// Checked and spent at once, so reads made together never spend past the rate.
  func spend(by peer: String) -> GatewayProblem? {
    let now = elapsed()
    guard let wait = reads.withLock({ $0.spend(peer, at: now) }) else { return nil }
    let seconds = GatewayProblem.seconds(toWait: wait)
    if lines.withLock({ $0.admit(peer, at: now) }) {
      logger.notice(
        "model_usage_reads_rate_limited", metadata: ["peer": "\(peer)", "retry_after_seconds": "\(seconds)"])
    }
    return .usageReadsRateLimited(retryAfterSeconds: seconds)
  }
}

/// The journal's answer to a ``UsageQuery``: the totals of each day of its window and each month the window touches,
/// whole, from the earliest day the journal keeps; and each budget of its scope as it stands now. Amounts are in
/// millionths of a USD.
struct UsageReport: Equatable, Sendable {
  /// The requests of a period: how many, what those settled were charged, and what those running reserve.
  struct Totals: Equatable, Sendable {
    let requests: Int64
    let charged: Int64
    let running: Int64
  }

  /// A day, `YYYY-MM-DD`, or a month, `YYYY-MM`, with a request, and its totals.
  struct Period: Equatable, Sendable {
    let name: String
    let totals: Totals
  }

  /// A budget of the query's scope now: its limit, nil when unlimited; what it counts, every settled request at its
  /// charge and every running one at its reservation, as a start is checked against it; and when it resets.
  struct Standing: Equatable, Sendable {
    let budget: Budget
    let limit: UInt64?
    let charged: Int64
    let resetsAt: Int64
  }

  /// The first day of the earliest month the journal keeps: the window is read from it at the earliest.
  let retainedFrom: String
  let days: [Period]
  let months: [Period]
  let budgets: [Standing]
}

/// Reads the usage journal for `getModelUsage`, under the budgets and retention of the gateway's settings.
struct ModelUsage: Sendable {
  let database: Database
  let limits: BudgetLimits
  let retentionMonths: Int64

  init(database: Database, settings: GatewaySettings) {
    self.database = database
    limits = BudgetLimits(settings)
    retentionMonths = settings.modelUsageRetentionMonths
  }

  /// The report of `query` at `now`, guarded time, which fixes the retention's earliest month and the budgets'
  /// periods as a start's commit fixes them. The window starts no earlier than the retention's first day, so rows a
  /// sweep has yet to let go of are never read. Read on the gateway's one connection, so no commit falls between its
  /// sums.
  func report(_ query: UsageQuery, at now: Int64) throws -> UsageReport {
    let period = UsagePeriod(at: now)
    let retainedFrom = period.earliestMonth(keeping: retentionMonths) + "-01"
    let from = max(query.from, retainedFrom)
    let (first, last) = (String(from.prefix(7)), String(query.to.prefix(7)))
    let signer: SQLiteValue
    let sums: (days: StaticString, months: StaticString)
    let months: (SQLiteValue, SQLiteValue)
    switch query.scope {
    case .identity(let identity):
      (signer, sums) = (.text(identity), (ModelUsageRows.signerDays, ModelUsageRows.signerMonths))
      months = (.text(first + "-01"), .text(last + "-31"))
    case .fleet:
      (signer, sums) = (.null, (ModelUsageRows.fleetDays, ModelUsageRows.fleetMonths))
      months = (.text(first), .text(last))
    }
    let limits = limits
    return try database.withConnection { connection in
      let days = try connection.rows(sums.days, [signer, .text(from), .text(query.to)], Self.period)
      let totals = try connection.rows(sums.months, [signer, months.0, months.1], Self.period)
      let budgets: [UsageReport.Standing]
      switch query.scope {
      case .identity(let identity):
        let spent = try connection.row(
          ModelUsageRows.deviceSpent,
          [.text(identity), .text(period.day), .text(period.month + "-01"), .text(period.month + "-31")]
        ) { (try $0.integer(0), try $0.integer(1)) }
        budgets = [(Budget.deviceDay, spent?.0), (.deviceMonth, spent?.1)].map {
          Self.standing($0, charged: $1, under: limits, in: period)
        }
      case .fleet:
        let spent = try connection.row(ModelUsageRows.fleetSpent, [.text(period.month)]) { try $0.integer(0) }
        budgets = [Self.standing(.fleetMonth, charged: spent, under: limits, in: period)]
      }
      return UsageReport(retainedFrom: retainedFrom, days: days, months: totals, budgets: budgets)
    }
  }

  private static func period(_ row: Row) throws -> UsageReport.Period {
    UsageReport.Period(
      name: try row.text(0),
      totals: UsageReport.Totals(
        requests: try row.integer(1), charged: try row.integer(2), running: try row.integer(3)))
  }

  private static func standing(
    _ budget: Budget, charged: Int64?, under limits: BudgetLimits, in period: UsagePeriod
  ) -> UsageReport.Standing {
    UsageReport.Standing(
      budget: budget, limit: limits.limit(of: budget), charged: charged ?? 0, resetsAt: budget.resets(period))
  }
}
