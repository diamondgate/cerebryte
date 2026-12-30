import CerebryteProtocol
import CerebryteStorage
import Foundation

/// The usage journal (`model_usage`, ``GatewayDatabase``, docs/spec/gateway.md, "The usage journal"): a row for each
/// model request committed, written in the transaction that commits it, `reserved` at its reservation until it is
/// settled in the transaction that records its end, and let go once its month is past the retention. No row holds
/// the start body's salt or any byte of the provider request or its reply.
enum ModelUsageRows {
  /// Rows let go at each sweep, at most, so letting go never makes one sweep slow.
  static let pruneBatch: Int64 = 256

  /// What `signer` (?1) was charged on the day ?2 and in the month whose first and last days are ?3 and ?4, running
  /// requests at their reservation; read from `model_usage_by_signer_day` alone.
  static let deviceSpent: StaticString = """
    SELECT coalesce(sum(CASE WHEN day = ?2 THEN amount END), 0), coalesce(sum(amount), 0) FROM (
      SELECT day, CASE settlement WHEN 'reserved' THEN reservation ELSE charged END AS amount
      FROM model_usage WHERE signer = ?1 AND day BETWEEN ?3 AND ?4)
    """

  /// What every device was charged in the month ?1, running requests at their reservation; read from
  /// `model_usage_by_month` alone.
  static let fleetSpent: StaticString = """
    SELECT coalesce(sum(CASE settlement WHEN 'reserved' THEN reservation ELSE charged END), 0)
    FROM model_usage WHERE month = ?1
    """

  // The totals of `getModelUsage` (``ModelUsage``), each period with a request: its requests, what those settled were
  // charged, which a running one is not, and what those running reserve. Each reads an index alone, which holds every
  // column it reads, and each takes the signer as ?1, which the fleet's do not read.

  /// The days of `signer` (?1) from ?2 to ?3, from `model_usage_by_signer_day`.
  static let signerDays: StaticString = """
    SELECT day, count(*), sum(charged), sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE signer = ?1 AND day BETWEEN ?2 AND ?3 GROUP BY day ORDER BY day
    """

  /// The months of `signer` (?1) whose days run from ?2 to ?3, from `model_usage_by_signer_day`.
  static let signerMonths: StaticString = """
    SELECT substr(day, 1, 7), count(*), sum(charged),
      sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE signer = ?1 AND day BETWEEN ?2 AND ?3 GROUP BY substr(day, 1, 7) ORDER BY 1
    """

  /// Every device's days from ?2 to ?3, from `model_usage_by_day`.
  static let fleetDays: StaticString = """
    SELECT day, count(*), sum(charged), sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE day BETWEEN ?2 AND ?3 GROUP BY day ORDER BY day
    """

  /// Every device's months from ?2 to ?3, from `model_usage_by_month`.
  static let fleetMonths: StaticString = """
    SELECT month, count(*), sum(charged), sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE month BETWEEN ?2 AND ?3 GROUP BY month ORDER BY month
    """

  /// The budgets a start of `reservation` by `signer` in `period` does not fit under `limits`, on `connection`, in
  /// the transaction that would commit it, so starts committed together are each counted; none when it fits every
  /// budget. Every request of the period counts, running ones at their reservation. The one that resets last comes
  /// first, the one a refusal names: the device's month before the gateway's, and either before the day. A day's prefix is its month, so the signer's
  /// month is read as a range of its days; each sum reads its index alone, which holds every column it reads, and a
  /// sum no budget limits is not read.
  static func overBudget(
    _ limits: BudgetLimits, reservation: UInt64, signer: String, period: UsagePeriod,
    on connection: Connection
  ) throws -> [Budget] {
    var spent: [Budget: Int64] = [:]
    if limits.deviceDay != nil || limits.deviceMonth != nil {
      let device = try connection.row(
        deviceSpent,
        [.text(signer), .text(period.day), .text(period.month + "-01"), .text(period.month + "-31")]
      ) { (try $0.integer(0), try $0.integer(1)) }
      (spent[.deviceDay], spent[.deviceMonth]) = (device?.0, device?.1)
    }
    if limits.fleetMonth != nil {
      spent[.fleetMonth] = try connection.row(fleetSpent, [.text(period.month)]) { try $0.integer(0) }
    }
    return [Budget.deviceMonth, .fleetMonth, .deviceDay].filter { budget in
      guard let limit = limits.limit(of: budget) else { return false }
      return UInt64(max(0, spent[budget] ?? 0)) + reservation > limit
    }
  }

  /// Journals `verified`, committed for `signer` at `now` in `period` with `reservation`, as `reserved`, on
  /// `connection`, in the transaction that commits it.
  static func insert(
    _ verified: VerifiedModelRequest, signer: String, reservation: UInt64, period: UsagePeriod, at now: Int64,
    on connection: Connection
  ) throws {
    try connection.run(
      """
      INSERT INTO model_usage
        (signer, unique_id, route, object, started_at, day, month, reservation, settlement, charged)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'reserved', 0)
      """, .text(signer), .blob(ModelRequestRows.bytes(of: verified.object.header.uniqueID)),
      .text(verified.route), .blob(verified.object.encoded), .integer(now), .text(period.day),
      .text(period.month), .integer(Int64(reservation)))
  }

  /// A request's journal row as it was settled: what it was charged and its reservation, both in millionths of a USD,
  /// and the tokens it journaled, when it journaled any.
  struct Settled: Equatable, Sendable {
    let charged: Int64
    let reservation: Int64
    let tokens: TokenCounts?
  }

  /// Settles `signer`'s request `uniqueID` by `settlement` at `now`, on `connection`, in the transaction that
  /// records its end: charged its usage held to its reservation, the reservation, or nothing. How it was settled;
  /// nil when it has no reserved row.
  static func settle(
    signer: String, uniqueID: UUID, by settlement: Settlement, at now: Int64, on connection: Connection
  ) throws -> Settled? {
    let usage = settlement.usage
    let model = usage.flatMap { Token.isValid($0.model) ? $0.model : nil }
    let tokens = model == nil ? nil : usage?.tokens
    try connection.run(
      """
      UPDATE model_usage SET settlement = ?3,
        charged = CASE ?3 WHEN 'usage' THEN min(?4, reservation) WHEN 'reservation' THEN reservation ELSE 0 END,
        model = ?5, input_tokens = ?6, output_tokens = ?7, cache_write_tokens = ?8, cache_read_tokens = ?9,
        ended_at = ?10
      WHERE signer = ?1 AND unique_id = ?2 AND settlement = 'reserved'
      """, .text(signer), .blob(ModelRequestRows.bytes(of: uniqueID)), .text(settlement.basis.rawValue),
      .integer(Int64(clamping: settlement.amount)), model.map { .text($0) } ?? .null,
      tokens.map { .integer($0.input) } ?? .null, tokens.map { .integer($0.output) } ?? .null,
      tokens.map { .integer($0.cacheWrite) } ?? .null, tokens.map { .integer($0.cacheRead) } ?? .null,
      .integer(now))
    guard connection.changes == 1 else { return nil }
    return try connection.row(
      "SELECT charged, reservation FROM model_usage WHERE signer = ?1 AND unique_id = ?2",
      [.text(signer), .blob(ModelRequestRows.bytes(of: uniqueID))]
    ) { Settled(charged: try $0.integer(0), reservation: try $0.integer(1), tokens: tokens) }
  }

  /// Rows a start settled at their reservation: how many, and what they were charged in all, in millionths of a USD.
  struct SettledReserved: Equatable, Sendable {
    let count: Int
    let charged: Int64
  }

  /// Settles every reserved row at its reservation at `now`, on `connection`, as a start ends what its last run left
  /// running: the gateway cannot know what those generated. What it settled.
  static func settleReserved(at now: Int64, on connection: Connection) throws -> SettledReserved {
    let settled = try connection.row(
      "SELECT count(*), coalesce(sum(reservation), 0) FROM model_usage WHERE settlement = 'reserved'"
    ) { SettledReserved(count: Int(try $0.integer(0)), charged: try $0.integer(1)) }
    try connection.run(
      """
      UPDATE model_usage SET settlement = 'reservation', charged = reservation, ended_at = ?1
      WHERE settlement = 'reserved'
      """, .integer(now))
    return settled ?? SettledReserved(count: 0, charged: 0)
  }

  /// Lets go of up to ``pruneBatch`` rows of months before `month`, `YYYY-MM`, never a reserved one: how many.
  static func prune(before month: String, in database: Database) throws -> Int {
    try database.withConnection { connection in
      try connection.run(
        """
        DELETE FROM model_usage WHERE (signer, unique_id) IN (
          SELECT signer, unique_id FROM model_usage WHERE month < ?1 AND settlement <> 'reserved' LIMIT ?2)
        """, .text(month), .integer(pruneBatch))
      return connection.changes
    }
  }
}
