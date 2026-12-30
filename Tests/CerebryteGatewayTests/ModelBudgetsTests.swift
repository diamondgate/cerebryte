import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// What model requests spend (docs/spec/gateway.md, "Budgets", "Settlement" and "The usage journal"): each start
// against its peer's starts a minute and the budgets, journaled as it is committed and settled as its end is recorded.

/// What a start on ``tenthRoutes`` reserves: 0.1 USD.
private let tenth: Int64 = 100_000

/// Routes whose `claude-opus` reserves exactly ``tenth`` for any request: no input price, and 100,000 output tokens
/// at 1 USD a million.
private var tenthRoutes: ModelRoutes {
  get throws {
    let route =
      #"{"name":"claude-opus","dialect":"anthropic-messages","model":"model-large","max_tokens":100000,"#
      + #""prices":{"input":0,"output":1000000,"cache_write":0,"cache_read":0},"#
      + #""versions":["2023-06-01"],"betas":[]}"#
    return try ModelRoutes(parsing: Data(#"{"routes":[\#(route)]}"#.utf8))
  }
}

/// The settings with these budgets, in whole USD, nil for unlimited, and starts a minute, room for 16 requests of
/// one identity at once.
private func budgeted(
  daily: Int64? = 1, monthly: Int64? = 100, fleet: Int64? = 300, perMinute: Int64 = 600
) -> GatewaySettings {
  var settings = GatewaySettings()
  settings.modelBudgetDeviceDailyUSD = daily
  settings.modelBudgetDeviceMonthlyUSD = monthly
  settings.modelBudgetFleetMonthlyUSD = fleet
  settings.modelStartsPerMinute = perMinute
  settings.modelStreamsPerIdentity = 16
  settings.modelStreamsTotal = 64
  return settings
}

/// A request's journal row, as read back.
struct JournalRow: Equatable {
  let day: String
  let month: String
  let reservation: Int64
  let settlement: String
  let charged: Int64
  let model: String?
  /// Input, output, cache write and cache read.
  let tokens: [Int64]?
}

extension Database {
  /// The journal row of `peer`'s request `id`.
  func journal(_ id: UUID, by peer: String = Fleet.laptop) throws -> JournalRow? {
    try withConnection { connection in
      try connection.row(
        """
        SELECT day, month, reservation, settlement, charged, model, input_tokens, output_tokens,
          cache_write_tokens, cache_read_tokens
        FROM model_usage WHERE signer = ?1 AND unique_id = ?2
        """, [.text(peer), .blob(ModelRequestRows.bytes(of: id))]
      ) { row in
        JournalRow(
          day: try row.text(0), month: try row.text(1), reservation: try row.integer(2),
          settlement: try row.text(3), charged: try row.integer(4),
          model: row.isNull(5) ? nil : try row.text(5),
          tokens: row.isNull(6)
            ? nil : [try row.integer(6), try row.integer(7), try row.integer(8), try row.integer(9)])
      }
    }
  }

  /// How many requests' rows and journal rows disagree: one ended whose journal row is still reserved, or one
  /// running whose journal row is settled.
  var inconsistent: Int64 {
    get throws {
      try withConnection { connection in
        try connection.row(
          """
          SELECT count(*) FROM model_requests r JOIN model_usage u
            ON r.signer = u.signer AND r.unique_id = u.unique_id
          WHERE (r.state = 'running') <> (u.settlement = 'reserved')
          """
        ) { try $0.integer(0) }
      } ?? 0
    }
  }

  /// Journals a request of `month`, `YYYY-MM`, by `peer`, on its first day, settled as `settlement` at `charged`.
  func journal(
    month: String, by peer: String = Fleet.laptop, settlement: String = "usage", charged: Int64 = 0,
    reservation: Int64 = 10_000_000
  ) throws {
    try withConnection { connection in
      try connection.run(
        """
        INSERT INTO model_usage
          (signer, unique_id, route, object, started_at, day, month, reservation, settlement, charged, ended_at)
        VALUES (?1, randomblob(16), 'claude-opus', x'00', 0, ?2 || '-01', ?2, ?5, ?3, ?4,
          CASE ?3 WHEN 'reserved' THEN NULL ELSE 0 END)
        """, .text(peer), .text(month), .text(settlement), .integer(charged), .integer(reservation))
    }
  }

  /// The months of the journal's rows, each once for each row, in order.
  var journaledMonths: [String] {
    get throws {
      try withConnection { connection in
        try connection.rows("SELECT month FROM model_usage ORDER BY month") { try $0.text(0) }
      }
    }
  }
}

extension GatewayScene {
  /// Commits `start`, by default a fresh one by `peer`, signed by `key` if the fleet has none of its own, reserving
  /// `reservation` against `budgets` at `time`, by default the scene's, on `database`: its id, or the refusal.
  func commit(
    _ start: Data? = nil, by peer: String = Fleet.laptop, key: SoftwareCompositeSigningKey? = nil,
    reserving reservation: Int64, under budgets: BudgetLimits, at time: Int64? = nil, on database: Database,
    admit: () -> GatewayProblem? = { nil }
  ) throws -> Result<UUID, GatewayProblem> {
    let (checked, verifier) = try checked(
      try start ?? self.start(by: peer, key: key, maxCost: 9_000_000_000_000), by: peer, on: database)
    do {
      let verified = try ModelRequestRows.commit(
        checked, presence: nil, reservation: UInt64(reservation), by: verifier, signer: peer, in: database,
        at: time ?? clock.unixSeconds, prunedBefore: 0, budgets: budgets, admit: admit)
      return .success(verified.object.header.uniqueID)
    } catch {
      return .failure(error)
    }
  }
}

/// The settlement of a reply that came to its end reporting a usage that costs `amount`.
private func used(_ amount: UInt64) -> Settlement {
  Settlement(
    end: .completed, status: 200, dispatched: true,
    charge: .priced(
      amount: amount, usage: ReportedUsage(model: "model-large", tokens: TokenCounts(input: 3, output: 4))))
}

private let nothing = Settlement(end: .completed, status: 500, dispatched: true, charge: nil)

/// The refusal of a start past `budget` at `time`, which does not fit the gateway's own month either when `fleetToo`.
private func over(_ budget: Budget, at time: Int64, fleetToo: Bool = false) -> Result<UUID, GatewayProblem> {
  let period = UsagePeriod(at: time)
  return .failure(
    .quotaExceeded(
      budget: budget, resetsAt: budget.resets(period),
      fleetResetsAt: budget == .fleetMonth || fleetToo ? period.monthEnds : nil))
}

// MARK: Budgets

/// A start must fit each budget with every request of its period: one that fills a budget exactly is committed, and
/// one past it is refused, naming the budget and when it resets, recording nothing and spending none of its peer's
/// starts. Another device's day is its own.
@Test(.timeLimit(.minutes(1))) func aStartMustFitTheBudgetAndOneThatFillsItExactlyIsCommitted() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let limits = BudgetLimits(budgeted(daily: 1))
  let now = scene.clock.unixSeconds
  var admitted = 0
  func commit(_ reservation: Int64, by peer: String = Fleet.laptop) throws -> Result<UUID, GatewayProblem> {
    try scene.commit(by: peer, reserving: reservation, under: limits, on: database) {
      admitted += 1
      return nil
    }
  }
  #expect(try commit(400_000).isSuccess)
  #expect(try commit(400_000).isSuccess)
  #expect(try commit(400_000) == over(.deviceDay, at: now))
  #expect(try commit(200_001) == over(.deviceDay, at: now))
  #expect(try commit(200_000).isSuccess)
  #expect(try commit(1) == over(.deviceDay, at: now))
  #expect(try commit(0).isSuccess)
  #expect(admitted == 4)
  #expect(try journaled(in: database) == 4)
  #expect(try commit(1_000_000, by: Fleet.phone).isSuccess)
}

/// Of several budgets a start does not fit, the one named is the one that resets last: the device's month before
/// the gateway's, and either before the day. The refusal also says when the gateway's month resets whenever the start
/// does not fit it, named or not. With none limited, nothing is refused.
@Test(.timeLimit(.minutes(1))) func theBudgetNamedIsTheOneThatResetsLast() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let now = scene.clock.unixSeconds
  let big: Int64 = 5_000_000_000_000
  let cases: [(BudgetLimits, Budget, fleetToo: Bool)] = [
    (BudgetLimits(budgeted(daily: 1, monthly: 1, fleet: 1)), .deviceMonth, true),
    (BudgetLimits(budgeted(daily: 1, monthly: nil, fleet: 1)), .fleetMonth, true),
    (BudgetLimits(budgeted(daily: 1, monthly: nil, fleet: nil)), .deviceDay, false),
    (BudgetLimits(budgeted(daily: nil, monthly: 1, fleet: nil)), .deviceMonth, false),
  ]
  for (limits, budget, fleetToo) in cases {
    #expect(
      try scene.commit(reserving: big, under: limits, on: database)
        == over(budget, at: now, fleetToo: fleetToo), "\(budget)")
  }
  let unlimited = BudgetLimits(budgeted(daily: nil, monthly: nil, fleet: nil))
  for _ in 0..<2 { #expect(try scene.commit(reserving: big, under: unlimited, on: database).isSuccess) }
}

/// Each budget's sum reads its index alone, which holds every column it reads, never a row and its object.
@Test(.timeLimit(.minutes(1))) func eachSumReadsACoveringIndex() throws {
  let device: StaticString = """
    EXPLAIN QUERY PLAN SELECT coalesce(sum(CASE WHEN day = ?2 THEN amount END), 0), coalesce(sum(amount), 0) FROM (
      SELECT day, CASE settlement WHEN 'reserved' THEN reservation ELSE charged END AS amount
      FROM model_usage WHERE signer = ?1 AND day BETWEEN ?3 AND ?4)
    """
  let fleet: StaticString = """
    EXPLAIN QUERY PLAN SELECT coalesce(sum(CASE settlement WHEN 'reserved' THEN reservation ELSE charged END), 0)
    FROM model_usage WHERE month = ?1
    """
  #expect(device.description == "EXPLAIN QUERY PLAN " + ModelUsageRows.deviceSpent.description)
  #expect(fleet.description == "EXPLAIN QUERY PLAN " + ModelUsageRows.fleetSpent.description)
  let database = try inMemoryGatewayDatabase()
  let plans = try database.withConnection { connection throws in
    [
      try connection.rows(
        device, [.text(Fleet.laptop), .text("2027-01-02"), .text("2027-01-01"), .text("2027-01-31")]
      ) { try $0.text(3) },
      try connection.rows(fleet, [.text("2027-01")]) { try $0.text(3) },
    ]
  }
  #expect(
    plans == [
      ["SEARCH model_usage USING COVERING INDEX model_usage_by_signer_day (signer=? AND day>? AND day<?)"],
      ["SEARCH model_usage USING COVERING INDEX model_usage_by_month (month=?)"],
    ])
}

/// A sum no budget limits is never read: with the journal out of reach, no limit reads nothing, and each limit reads
/// its sum; with the month out of reach, the device's budgets alone read only theirs.
@Test(.timeLimit(.minutes(1))) func aSumNoBudgetLimitsIsNotRead() throws {
  let database = try inMemoryGatewayDatabase()
  let period = UsagePeriod(at: Fleet.start)
  func over(_ limits: BudgetLimits, on connection: Connection) throws -> Budget? {
    try ModelUsageRows.overBudget(
      limits, reservation: 1, signer: Fleet.laptop, period: period, on: connection
    ).first
  }
  try database.withConnection { connection throws in
    try connection.execute("CREATE TEMP VIEW model_usage AS SELECT 1 AS unreadable")
    #expect(try over(BudgetLimits(budgeted(daily: nil, monthly: nil, fleet: nil)), on: connection) == nil)
    #expect(throws: SQLiteError.self) {
      try over(BudgetLimits(budgeted(daily: nil, monthly: nil, fleet: 1)), on: connection)
    }
    #expect(throws: SQLiteError.self) {
      try over(BudgetLimits(budgeted(daily: 1, monthly: nil, fleet: nil)), on: connection)
    }
    #expect(throws: SQLiteError.self) {
      try over(BudgetLimits(budgeted(daily: nil, monthly: 1, fleet: nil)), on: connection)
    }
    try connection.execute("DROP VIEW temp.model_usage")
    try connection.execute(
      "CREATE TEMP VIEW model_usage AS SELECT signer, day, settlement, reservation, charged FROM main.model_usage"
    )
    #expect(try over(BudgetLimits(budgeted(daily: 1, monthly: 1, fleet: nil)), on: connection) == nil)
  }
}

/// The gateway's month counts every device's requests, and a device's day and month only its own.
@Test(.timeLimit(.minutes(1))) func theGatewaysMonthCountsEveryDevice() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let limits = BudgetLimits(budgeted(daily: 1, monthly: 1, fleet: 2))
  #expect(try scene.commit(reserving: 1_000_000, under: limits, on: database).isSuccess)
  #expect(try scene.commit(by: Fleet.phone, reserving: 1_000_000, under: limits, on: database).isSuccess)
  #expect(
    try scene.commit(
      by: GatewayScene.tablet, key: scene.tabletKey, reserving: 1, under: limits, on: database)
      == over(.fleetMonth, at: scene.clock.unixSeconds))
}

/// A running request counts at its reservation and a settled one at what it was charged: its usage, held to its
/// reservation, or nothing.
@Test(.timeLimit(.minutes(1))) func aRunningRequestCountsAtItsReservationAndASettledOneAtItsCharge() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let limits = BudgetLimits(budgeted(daily: 1))
  let now = scene.clock.unixSeconds
  func end(_ id: UUID, by settlement: Settlement) throws -> Int64?? {
    try ModelRequestRows.end(
      signer: Fleet.laptop, uniqueID: id, as: .completed, length: 0, settlement: settlement, at: now,
      in: database
    ).map(\.settled?.charged)
  }
  let first = try scene.commit(reserving: 1_000_000, under: limits, on: database).get()
  #expect(try scene.commit(reserving: 1, under: limits, on: database) == over(.deviceDay, at: now))
  #expect(try end(first, by: used(250_000)) == 250_000)
  #expect(try end(first, by: used(1)) == nil)
  let second = try scene.commit(reserving: 750_000, under: limits, on: database).get()
  #expect(try scene.commit(reserving: 1, under: limits, on: database) == over(.deviceDay, at: now))
  #expect(try end(second, by: nothing) == 0)
  #expect(try scene.commit(reserving: 750_000, under: limits, on: database).isSuccess)
  #expect(
    try database.journal(first)
      == JournalRow(
        day: UsagePeriod(at: now).day, month: UsagePeriod(at: now).month, reservation: 1_000_000,
        settlement: "usage", charged: 250_000, model: "model-large", tokens: [3, 4, 0, 0]))
  #expect(try database.journal(second)?.settlement == "none")
  #expect(try database.journal(second)?.tokens == nil)
}

/// A usage that costs more than the reservation is charged the reservation: never more.
@Test(.timeLimit(.minutes(1))) func aChargeIsNeverMoreThanTheReservation() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let limits = BudgetLimits(budgeted())
  for amount: UInt64 in [100_001, 5_000_000, .max] {
    let id = try scene.commit(reserving: tenth, under: limits, on: database).get()
    #expect(
      try ModelRequestRows.end(
        signer: Fleet.laptop, uniqueID: id, as: .completed, length: 0, settlement: used(amount),
        at: scene.clock.unixSeconds, in: database)?.settled?.charged == tenth, "\(amount)")
    #expect(try database.journal(id)?.charged == tenth)
    #expect(try database.journal(id)?.settlement == "usage")
  }
}

/// A request counts in the UTC day and month of its commit, however late it is settled: one committed in the last
/// second of a month and settled in the next stays in its day and month.
@Test(.timeLimit(.minutes(1))) func aRequestSettledAfterMidnightStaysInItsDay() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let limits = BudgetLimits(budgeted(daily: 1, monthly: 1))
  let lastSecond: Int64 = 1_801_439_999  // 2027-01-31T23:59:59Z
  let id = try scene.commit(reserving: 1_000_000, under: limits, at: lastSecond, on: database).get()
  #expect(
    try ModelRequestRows.end(
      signer: Fleet.laptop, uniqueID: id, as: .canceled, length: 0,
      settlement: Settlement(end: .canceled, status: nil, dispatched: true, charge: nil), at: lastSecond + 6,
      in: database)?.settled?.charged == 1_000_000)
  #expect(try database.journal(id)?.day == "2027-01-31")
  #expect(try database.journal(id)?.month == "2027-01")
  #expect(
    try scene.commit(reserving: 1, under: limits, at: lastSecond, on: database)
      == over(.deviceMonth, at: lastSecond))
  #expect(try scene.commit(reserving: 1_000_000, under: limits, at: lastSecond + 1, on: database).isSuccess)
}

// MARK: The journal

/// A journal row holds the request's signed object and what it is charged, never the provider request, none of its
/// prompt, and never the start body's salt, in any form; nor does any file of the database.
@Test(.timeLimit(.minutes(1))) func theJournalNeverHoldsThePromptOrTheSalt() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let prompt = "a prompt the journal must never hold, 7c1e9f"
  let provider = Data(
    #"{"model":"model-large","max_tokens":10,"stream":true,"messages":[{"role":"user","content":"\#(prompt)"}]}"#
      .utf8)
  let start = try scene.start(provider: provider, maxCost: 9_000_000_000_000)
  let length = Int(start.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
  let salt = start.dropFirst(4 + length).prefix(32)
  #expect(start.suffix(provider.count) == provider)
  let id = try scene.commit(start, reserving: tenth, under: BudgetLimits(budgeted()), on: database).get()
  _ = try ModelRequestRows.end(
    signer: Fleet.laptop, uniqueID: id, as: .completed, length: 9, settlement: used(5),
    at: scene.clock.unixSeconds, in: database)
  let forbidden = [Data(prompt.utf8), Data(salt), Data(provider)].flatMap { secret in
    [
      secret, Data(secret.base64EncodedString().utf8),
      Data(secret.map { String(format: "%02x", $0) }.joined().utf8),
    ]
  }
  let columns = try database.withConnection { connection in
    try connection.rows(
      """
      SELECT CAST(signer AS BLOB), unique_id, CAST(route AS BLOB), object, CAST(day AS BLOB),
        CAST(month AS BLOB), CAST(settlement AS BLOB), CAST(model AS BLOB)
      FROM model_usage
      """
    ) { row in try (0..<8).map { row.isNull($0) ? Data() : try row.blob($0) } }
  }
  #expect(columns.count == 1)
  for column in columns.joined() {
    for secret in forbidden { #expect(column.range(of: secret) == nil) }
  }
  #expect(columns.first?[3].isEmpty == false)
  let files = try FileManager.default.contentsOfDirectory(atPath: scene.directory.path)
    .filter { $0.hasPrefix("gateway.sqlite") }
  #expect(!files.isEmpty)
  for file in files {
    let bytes = try Data(contentsOf: URL(fileURLWithPath: scene.directory.path + "/" + file))
    for secret in forbidden { #expect(bytes.range(of: secret) == nil, "\(file)") }
  }
}

/// A request's end and its settlement are recorded in one transaction: a settlement that fails leaves the request
/// running, so its end is recorded again, settlement and all.
@Test(.timeLimit(.minutes(1))) func anEndAndItsSettlementAreRecordedTogether() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let id = try scene.commit(reserving: tenth, under: BudgetLimits(budgeted()), on: database).get()
  try database.withConnection {
    try $0.execute(
      "CREATE TEMP TRIGGER fault BEFORE UPDATE ON model_usage BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  func end() throws -> Int64?? {
    try ModelRequestRows.end(
      signer: Fleet.laptop, uniqueID: id, as: .completed, length: 9, settlement: used(40),
      at: scene.clock.unixSeconds, in: database
    ).map(\.settled?.charged)
  }
  #expect(throws: SQLiteError.self) { try end() }
  #expect(try ModelRequestRows.row(signer: Fleet.laptop, uniqueID: id, in: database)?.state == "running")
  #expect(try database.journal(id)?.settlement == "reserved")
  #expect(throws: SQLiteError.self) {
    try ModelRequestRows.endRunning(as: .shutdown, at: scene.clock.unixSeconds, in: database)
  }
  #expect(try ModelRequestRows.row(signer: Fleet.laptop, uniqueID: id, in: database)?.state == "running")
  try database.withConnection { try $0.execute("DROP TRIGGER fault") }
  #expect(try end() == 40)
  #expect(try ModelRequestRows.row(signer: Fleet.laptop, uniqueID: id, in: database)?.state == "completed")
  #expect(try database.journal(id)?.settlement == "usage")
  #expect(try database.inconsistent == 0)
}

/// A start ends what its last run left running, and charges each its reservation: it cannot know what they
/// generated. A request settled before keeps its charge, and is not among those it settled.
@Test(.timeLimit(.minutes(1))) func aRestartChargesWhatWasLeftRunningItsReservation() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let limits = BudgetLimits(budgeted())
  let (settled, running) = (
    try scene.commit(reserving: tenth, under: limits, on: database).get(),
    try scene.commit(reserving: tenth, under: limits, on: database).get()
  )
  _ = try ModelRequestRows.end(
    signer: Fleet.laptop, uniqueID: settled, as: .completed, length: 0, settlement: used(7),
    at: scene.clock.unixSeconds, in: database)
  #expect(
    try ModelRequestRows.endRunning(as: .shutdown, at: scene.clock.unixSeconds, in: database)
      == ModelRequestRows.EndedRunning(requests: 1, settled: .init(count: 1, charged: tenth)))
  #expect(try database.journal(settled)?.charged == 7)
  #expect(try database.journal(running)?.settlement == "reservation")
  #expect(try database.journal(running)?.charged == tenth)
  #expect(try database.inconsistent == 0)
}

/// A journal row is reserved, charged nothing and not ended, or settled and ended: charged its reservation by
/// `reservation`, nothing by `none`, and by `usage` from nothing to its reservation, never more; its day is in its
/// month; its model and its tokens are all there or none.
@Test(.timeLimit(.minutes(1))) func aJournalRowIsReservedOrSettledWithinItsReservation() throws {
  let database = try inMemoryGatewayDatabase()
  func insert(
    _ settlement: String, charged: Int64, endedAt: Int64? = 1, day: String = "2027-01-15",
    month: String = "2027-01", model: String? = nil, tokens: Int64? = nil, output: Int64? = nil
  ) throws {
    try database.withConnection { connection in
      try connection.run(
        """
        INSERT INTO model_usage
          (signer, unique_id, route, object, started_at, day, month, reservation, settlement, charged, model,
           input_tokens, output_tokens, cache_write_tokens, cache_read_tokens, ended_at)
        VALUES ('laptop', randomblob(16), 'claude-opus', x'00', 0, ?1, ?2, 10, ?3, ?4, ?5, ?6, ?7, ?6, ?6, ?8)
        """, .text(day), .text(month), .text(settlement), .integer(charged), model.map { .text($0) } ?? .null,
        tokens.map { .integer($0) } ?? .null, (output ?? tokens).map { .integer($0) } ?? .null,
        endedAt.map { .integer($0) } ?? .null)
    }
  }
  try insert("reserved", charged: 0, endedAt: nil)
  try insert("reservation", charged: 10)
  try insert("none", charged: 0)
  for charged: Int64 in [0, 7, 10] { try insert("usage", charged: charged) }
  try insert("usage", charged: 3, model: "model-large", tokens: 0)
  try insert("reservation", charged: 10, model: "model-other", tokens: 5)
  let refused: [() throws -> Void] = [
    { try insert("usage", charged: 11) }, { try insert("usage", charged: -1) },
    { try insert("reservation", charged: 9) }, { try insert("none", charged: 1) },
    { try insert("reserved", charged: 1, endedAt: nil) }, { try insert("reserved", charged: 0) },
    { try insert("usage", charged: 1, endedAt: nil) }, { try insert("settled", charged: 0) },
    { try insert("usage", charged: 1, day: "2027-02-01") },
    { try insert("usage", charged: 1, day: "2027-1-15") },
    { try insert("usage", charged: 1, month: "2027-1") },
    { try insert("usage", charged: 1, model: "model-large") },
    { try insert("usage", charged: 1, tokens: 1) },
    { try insert("usage", charged: 1, model: "m", tokens: -1) },
    { try insert("usage", charged: 1, model: "m", tokens: 1, output: -1) },
  ]
  for (index, insert) in refused.enumerated() {
    #expect(throws: SQLiteError.self, "\(index)") { try insert() }
  }
  #expect(try journaled(in: database) == 8)
}

/// The journal lets go of rows of months before the one given, a batch at a time, and never of a reserved row.
@Test(.timeLimit(.minutes(1))) func pruningLetsGoOfEarlierMonthsInBatchesNeverAReservedRow() throws {
  let database = try inMemoryGatewayDatabase()
  for _ in 0..<300 { try database.journal(month: "2025-12") }
  try database.journal(month: "2025-11", settlement: "reservation", charged: 10_000_000)
  try database.journal(month: "2025-11", settlement: "none")
  try database.journal(month: "2025-01", settlement: "reserved")
  try database.journal(month: "2026-01")
  #expect(try ModelUsageRows.prune(before: "2026-01", in: database) == 256)
  #expect(try ModelUsageRows.prune(before: "2026-01", in: database) == 46)
  #expect(try ModelUsageRows.prune(before: "2026-01", in: database) == 0)
  #expect(try database.journaledMonths == ["2025-01", "2026-01"])
}

/// At each sweep the gateway keeps `model_usage_retention_months` months, the current one counted, by guarded time,
/// and logs what it let go.
@Test(.timeLimit(.minutes(1)), arguments: [(13, "2026-01"), (2, "2026-12")])
func theSweepKeepsTheRetentionsMonths(months: Int64, earliest: String) throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelUsageRetentionMonths = months
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings)
  defer { gateway.requests.endAll(because: .stopped) }
  #expect(UsagePeriod(at: scene.clock.unixSeconds).month == "2027-01")
  let before = UsagePeriod(at: scene.clock.unixSeconds).month(before: Int(months))
  for month in [before, earliest, "2027-01"] { try gateway.database.journal(month: month) }
  try gateway.database.journal(month: "2020-01", settlement: "reserved")
  gateway.requests.sweep()
  #expect(try gateway.database.journaledMonths == ["2020-01", earliest, "2027-01"])
  #expect(scene.log.entries("model_usage_pruned").map { $0.metadata["count"]?.description } == ["1"])
  #expect(gateway.metrics.value(MetricCatalog.modelUsagePrunedTotal) == 1)
  #expect(gateway.metrics.value(MetricCatalog.modelUsageJournalRows) == 3)
  gateway.requests.sweep()
  #expect(scene.log.entries("model_usage_pruned").count == 1)
  #expect(gateway.metrics.value(MetricCatalog.modelUsagePrunedTotal) == 1)
}

/// A gateway gauges its journal as it starts and at each sweep: its rows, and what its month by guarded time counts,
/// running requests at their reservation, against its budget; past `model_fleet_budget_alert_percent` of it, the
/// threshold alert is raised once. A journal that cannot be read is logged once a minute and leaves the gauges.
@Test(.timeLimit(.minutes(1))) func theSweepGaugesTheJournalAndRaisesTheThresholdOnce() throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  try database.journal(month: "2027-01", charged: 700_000, reservation: 1_000_000)
  try database.journal(month: "2026-12", charged: 900_000, reservation: 1_000_000)
  var settings = budgeted(fleet: 1)
  settings.modelFleetBudgetAlertPercent = 80
  let gateway = try scene.gateway(on: database, settings: settings)
  defer { gateway.requests.endAll(because: .stopped) }
  #expect(gateway.metrics.value(MetricCatalog.modelUsageJournalRows) == 2)
  #expect(gateway.metrics.value(MetricCatalog.modelFleetMonthChargedMicrousd) == 700_000)
  #expect(gateway.metrics.value(MetricCatalog.modelFleetMonthBudgetMicrousd) == 1_000_000)
  #expect(gateway.metrics.value(MetricCatalog.alertsTotal, ["alert": "model_fleet_budget_threshold"]) == nil)
  try database.journal(month: "2027-01", settlement: "reserved", reservation: 100_000)
  gateway.requests.sweep()
  #expect(gateway.metrics.value(MetricCatalog.modelUsageJournalRows) == 3)
  #expect(gateway.metrics.value(MetricCatalog.modelFleetMonthChargedMicrousd) == 800_000)
  gateway.requests.sweep()
  #expect(gateway.metrics.value(MetricCatalog.alertsTotal, ["alert": "model_fleet_budget_threshold"]) == 1)
  #expect(scene.log.entries("model_fleet_budget_threshold").count == 1)
  try database.withConnection { connection in
    try connection.execute("CREATE TEMP VIEW model_usage AS SELECT 1 AS unreadable")
  }
  gateway.requests.sweep()
  gateway.requests.sweep()
  #expect(scene.log.entries("model_usage_unread").count == 1)
  #expect(gateway.metrics.value(MetricCatalog.modelUsageJournalRows) == 3)
}

// MARK: Starts through the gateway

/// Starts made together are each counted against the budget with the others: of K + 3 at once against a budget that
/// takes K, exactly K are committed and 3 refused, counted and logged once.
@Test(.timeLimit(.minutes(1))) func startsMadeTogetherNeverSpendPastTheBudget() async throws {
  let scene = try GatewayScene()
  let gate = Gate()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: 1), transport: FakeTransport([], gate: gate),
    routes: try tenthRoutes)
  defer {
    gate.open()
    gateway.requests.endAll(because: .stopped)
  }
  let starts = try (0..<13).map { _ in try scene.start() }
  let results = await withTaskGroup(of: Result<UUID, GatewayProblem>.self) { group in
    for start in starts { group.addTask { gateway.start(start) } }
    return await group.reduce(into: []) { $0.append($1) }
  }
  #expect(results.filter(\.isSuccess).count == 10)
  #expect(results.filter { $0 == over(.deviceDay, at: scene.clock.unixSeconds) }.count == 3)
  #expect(try journaled(in: gateway.database) == 10)
  #expect(gateway.metrics.series(MetricCatalog.modelRefusalsTotal) == [["reason": "quota_exceeded"]: 3])
  let logged = scene.log.entries("model_device_budget_reached")
  #expect(logged.count == 1)
  #expect(logged.first?.level == .info)
  #expect(logged.first?.metadata["budget"]?.description == "device_day")
  #expect(logged.first?.metadata["limit_usd"]?.description == "1")
  #expect(scene.log.entries("model_budget_reached").isEmpty)
  #expect(gateway.metrics.series(MetricCatalog.modelBudgetRefusalsTotal) == [["budget": "device_day"]: 3])
  #expect(gateway.metrics.value(MetricCatalog.alertsTotal, ["alert": "model_fleet_budget_reached"]) == nil)
}

/// Starts past the gateway's own budget are each counted by it, and raise its alert once for the month, with the
/// log line of the refusal.
@Test(.timeLimit(.minutes(1))) func startsPastTheFleetBudgetRaiseItsAlertOnce() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: nil, monthly: nil, fleet: 1),
    transport: FakeTransport([], gate: Gate()), routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  for _ in 0..<10 { #expect(gateway.start(try scene.start()).isSuccess) }
  for _ in 0..<3 {
    #expect(gateway.start(try scene.start()) == over(.fleetMonth, at: scene.clock.unixSeconds))
  }
  #expect(gateway.metrics.series(MetricCatalog.modelBudgetRefusalsTotal) == [["budget": "fleet_month"]: 3])
  #expect(gateway.metrics.value(MetricCatalog.alertsTotal, ["alert": "model_fleet_budget_reached"]) == 1)
  let raised = scene.log.entries("model_fleet_budget_reached")
  #expect(raised.map { $0.metadata["limit_usd"]?.description } == ["1"])
  #expect(scene.log.entries("model_budget_reached").count == 1)
}

/// A start that does not fit the gateway's own month raises its alert, and logs its line, though the device's month,
/// which resets with it, is the budget named: three devices each at their month, which fill the gateway's.
@Test(.timeLimit(.minutes(1))) func startsPastTheFleetBudgetUnderADevicesNameRaiseItsAlertOnce() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: nil, monthly: 1, fleet: 3),
    transport: FakeTransport([], gate: Gate()), routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  let day = UsagePeriod(at: scene.clock.unixSeconds).day
  for device in [Fleet.laptop, Fleet.phone, GatewayScene.tablet] {
    try gateway.database.journal(day: day, by: device, charged: 1_000_000)
  }
  let refused = over(.deviceMonth, at: scene.clock.unixSeconds, fleetToo: true)
  #expect(gateway.start(try scene.start()) == refused)
  #expect(gateway.start(try scene.start()) == refused)
  #expect(gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone) == refused)
  #expect(gateway.metrics.series(MetricCatalog.modelBudgetRefusalsTotal) == [["budget": "device_month"]: 3])
  #expect(gateway.metrics.value(MetricCatalog.alertsTotal, ["alert": "model_fleet_budget_reached"]) == 1)
  let raised = scene.log.entries("model_fleet_budget_reached")
  #expect(raised.map { $0.metadata["budget"]?.description } == ["fleet_month"])
  #expect(raised.map { $0.metadata["limit_usd"]?.description } == ["3"])
  let line = scene.log.entries("model_budget_reached")
  #expect(line.map { $0.metadata["budget"]?.description } == ["fleet_month"])
  #expect(line.map { $0.metadata["limit_usd"]?.description } == ["3"])
  #expect(
    line.map { $0.metadata["resets_at"]?.description }
      == ["\(UsagePeriod(at: scene.clock.unixSeconds).monthEnds)"])
  #expect(
    scene.log.entries("model_device_budget_reached").map { $0.metadata["peer"]?.description } == [
      Fleet.laptop, Fleet.phone,
    ])
}

/// A copy committed while another copy of the same start waits makes the other a repeat, answered its id, though
/// the budget is now full: the replay record is checked before the budgets.
@Test(.timeLimit(.minutes(1))) func aCopyThatFillsTheBudgetLeavesTheOtherARepeat() throws {
  let scene = try GatewayScene()
  let once = Once()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: 1), transport: FakeTransport([], gate: Gate()),
    routes: try tenthRoutes, requestInterleaving: ModelRequests.Interleaving(afterClaim: { once.run() }))
  defer { gateway.requests.endAll(because: .stopped) }
  for _ in 0..<9 { #expect(gateway.start(try scene.start()).isSuccess) }
  let start = try scene.start()
  let copy = Mutex<Result<UUID, GatewayProblem>?>(nil)
  once.set { copy.withLock { $0 = gateway.start(start) } }
  let first = gateway.start(start)
  #expect(first.isSuccess)
  #expect(copy.withLock { $0 } == first)
  #expect(try journaled(in: gateway.database) == 10)
  #expect(gateway.start(try scene.start()) == over(.deviceDay, at: scene.clock.unixSeconds))
  #expect(gateway.start(start) == first)
}

/// A copy committed while another copy of the same start waits before its limits makes the other a repeat, verified
/// again and answered its id, though the copy spent the peer's last start, or took its last place: neither refusal is
/// counted.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aCopyCommittedBeforeTheLimitsLeavesTheOtherARepeat(pastTheRate: Bool) throws {
  let scene = try GatewayScene()
  let once = Once()
  var settings = budgeted(perMinute: pastTheRate ? 1 : 600)
  if !pastTheRate { settings.modelStreamsPerIdentity = 1 }
  let verified = Mutex(0)
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([], gate: Gate()),
    routes: try tenthRoutes,
    requestInterleaving: ModelRequests.Interleaving(
      beforeLimits: { once.run() }, verifyingCopy: { verified.withLock { $0 += 1 } }))
  defer { gateway.requests.endAll(because: .stopped) }
  let start = try scene.start()
  let copy = Mutex<Result<UUID, GatewayProblem>?>(nil)
  once.set { copy.withLock { $0 = gateway.start(start) } }
  let first = gateway.start(start)
  #expect(first.isSuccess)
  #expect(copy.withLock { $0 } == first)
  #expect(verified.withLock { $0 } == 1)
  #expect(gateway.metrics.series(MetricCatalog.modelRefusalsTotal).isEmpty)
  let refusal: GatewayProblem = pastTheRate ? .startsRateLimited(retryAfterSeconds: 60) : .overCapacity
  #expect(gateway.start(try scene.start()) == .failure(refusal))
  #expect(
    gateway.metrics.series(MetricCatalog.modelRefusalsTotal) == [
      ["reason": pastTheRate ? "rate_limited" : "over_capacity"]: 1
    ])
  #expect(try journaled(in: gateway.database) == 1)
}

/// A start past its limits that reuses the unique id of an older request of its peer's, whose replay record has
/// expired while its row is kept, with other content, is no copy of it: the row's content hash tells them apart, so
/// it is not verified again and its refusal stands, counted.
@Test(.timeLimit(.minutes(1))) func aStartPastItsLimitsWithAnOlderRequestsIDIsNotVerifiedAgain() throws {
  let scene = try GatewayScene()
  var settings = budgeted()
  settings.modelStreamsPerIdentity = 1
  let verified = Mutex(0)
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([], gate: Gate()),
    routes: try tenthRoutes,
    requestInterleaving: ModelRequests.Interleaving(verifyingCopy: { verified.withLock { $0 += 1 } }))
  defer { gateway.requests.endAll(because: .stopped) }
  let id = SignedObjectHeader.newUniqueID()
  #expect(try gateway.start(try scene.start(uniqueID: id)).get() == id)
  scene.clock.advance(by: TimeInterval(ModelRequests.replayWindow + 1))
  let other = try scene.start(maxCost: 9_000_000, uniqueID: id)
  #expect(gateway.start(other) == .failure(.overCapacity))
  #expect(verified.withLock { $0 } == 0)
  #expect(gateway.metrics.series(MetricCatalog.modelRefusalsTotal) == [["reason": "over_capacity"]: 1])
  #expect(gateway.start(try scene.start()) == .failure(.overCapacity))
  #expect(verified.withLock { $0 } == 0)
  #expect(try journaled(in: gateway.database) == 1)
}

/// A start past its peer's starts a minute is refused `rate_limited` before capacity is checked, and never reaches
/// the database; then capacity comes before the commit; and in the commit a start over `max_cost` is refused
/// `max_cost_exceeded` even when the budget is full too.
@Test(.timeLimit(.minutes(1))) func theRateComesBeforeCapacityAndMaxCostBeforeTheBudgets() throws {
  let scene = try GatewayScene()
  var settings = budgeted(daily: 1, perMinute: 10)
  settings.modelStreamsTotal = 11
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([], gate: Gate()),
    routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  for _ in 0..<10 { #expect(gateway.start(try scene.start()).isSuccess) }
  let phone = try gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).get()
  try gateway.database.withConnection {
    try $0.execute(
      "CREATE TEMP TRIGGER fault BEFORE INSERT ON replay_entries BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  #expect(
    gateway.start(try scene.start(maxCost: tenth - 1)) == .failure(.startsRateLimited(retryAfterSeconds: 6)))
  scene.clock.advance(by: 6)
  #expect(gateway.start(try scene.start(maxCost: tenth - 1)) == .failure(.overCapacity))
  _ = try gateway.requests.cancel(ModelRequests.text(of: phone), by: Fleet.phone).get()
  #expect(gateway.start(try scene.start()) == .failure(.modelRequest(.object(.replayStoreUnavailable))))
  try gateway.database.withConnection { try $0.execute("DROP TRIGGER fault") }
  #expect(
    gateway.start(try scene.start(maxCost: tenth - 1))
      == .failure(.modelRequest(.maxCostExceeded(reservation: UInt64(tenth)))))
  #expect(gateway.start(try scene.start(maxCost: tenth)) == over(.deviceDay, at: scene.clock.unixSeconds))
  #expect(
    gateway.metrics.series(MetricCatalog.modelRefusalsTotal) == [
      ["reason": "rate_limited"]: 1, ["reason": "over_capacity"]: 1, ["reason": "quota_exceeded"]: 1,
    ])
}

/// Past `model_starts_per_minute` a start is refused `rate_limited`, with the seconds until its peer may start
/// another, counted and logged once a minute. A start refused for anything else spends none of them, and neither
/// does a repeat; another device's are its own.
@Test(.timeLimit(.minutes(1))) func pastItsStartsAMinuteAStartIsRefusedRateLimited() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: 10, perMinute: 2),
    transport: FakeTransport([], gate: Gate()))
  defer { gateway.requests.endAll(because: .stopped) }
  #expect(gateway.start(try scene.start(maxCost: 1)).isFailure)
  #expect(gateway.start(try scene.start(route: "claude-none")).isFailure)
  try gateway.database.journal(
    month: UsagePeriod(at: scene.clock.unixSeconds).month, charged: 10_000_000)
  try gateway.database.withConnection {
    try $0.run("UPDATE model_usage SET day = ?1", .text(UsagePeriod(at: scene.clock.unixSeconds).day))
  }
  for _ in 0..<3 {
    #expect(gateway.start(try scene.start()) == over(.deviceDay, at: scene.clock.unixSeconds))
  }
  try gateway.database.withConnection { try $0.run("DELETE FROM model_usage") }
  let start = try scene.start()
  let id = try gateway.start(start).get()
  #expect(gateway.start(start) == .success(id))
  #expect(gateway.start(try scene.start()).isSuccess)
  #expect(gateway.start(try scene.start()) == .failure(.startsRateLimited(retryAfterSeconds: 30)))
  #expect(gateway.start(start) == .success(id))
  #expect(gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).isSuccess)
  scene.clock.advance(by: 29)
  #expect(gateway.start(try scene.start()) == .failure(.startsRateLimited(retryAfterSeconds: 1)))
  scene.clock.advance(by: 1)
  #expect(gateway.start(try scene.start()).isSuccess)
  #expect(gateway.start(try scene.start()) == .failure(.startsRateLimited(retryAfterSeconds: 30)))
  #expect(
    gateway.metrics.series(MetricCatalog.modelRefusalsTotal) == [
      ["reason": "rate_limited"]: 3, ["reason": "quota_exceeded"]: 3,
    ])
  let logged = scene.log.entries("model_start_rate_limited")
  #expect(logged.map { $0.metadata["retry_after_seconds"]?.description } == ["30"])
  #expect(logged.first?.level == .notice)
  #expect(logged.first?.metadata["peer"]?.description == Fleet.laptop)
}

/// The gateway's own month is logged as a warning when a start is refused for it, once a minute.
@Test(.timeLimit(.minutes(1))) func theGatewaysBudgetReachedIsAWarningOnceAMinute() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: nil, monthly: nil, fleet: 1),
    transport: FakeTransport([], gate: Gate()), routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  for index in 0..<10 {
    let peer = index % 2 == 0 ? Fleet.laptop : Fleet.phone
    #expect(gateway.start(try scene.start(by: peer), by: peer).isSuccess)
  }
  for _ in 0..<2 {
    #expect(gateway.start(try scene.start()) == over(.fleetMonth, at: scene.clock.unixSeconds))
  }
  scene.clock.advance(by: 60)
  #expect(gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).isFailure)
  let logged = scene.log.entries("model_budget_reached")
  #expect(logged.count == 2)
  #expect(logged.allSatisfy { $0.level == .warning })
  #expect(logged.first?.metadata["budget"]?.description == "fleet_month")
  #expect(logged.first?.metadata["limit_usd"]?.description == "1")
  #expect(logged.first?.metadata["peer"] == nil)
}

/// A start counts in the day of guarded time: with the clock set back across midnight, a start counts in the day
/// the gateway already reached, never the one before.
@Test(.timeLimit(.minutes(1))) func aClockSetBackAcrossMidnightCountsInTheDayReached() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(daily: 1), transport: FakeTransport([], gate: Gate()),
    routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  func refresh() throws {
    try gateway.roster.receive(
      DeliveredRosters(
        rosters: [scene.roster.encoded], rosterVersion: scene.roster.rosterVersion,
        checkpoint: try scene.fleet.checkpoint(of: scene.roster)))
  }
  scene.clock.advance(by: 57_598)  // 2027-01-15T23:59:58Z
  try refresh()
  for _ in 0..<10 { #expect(gateway.start(try scene.start()).isSuccess) }
  #expect(gateway.start(try scene.start()) == over(.deviceDay, at: scene.clock.unixSeconds))
  scene.clock.advance(by: 4)
  let after = try gateway.start(try scene.start()).get()
  scene.clock.advance(by: -5)
  #expect(UsagePeriod(at: scene.clock.unixSeconds).day == "2027-01-15")
  let back = try gateway.start(try scene.start()).get()
  #expect(try gateway.database.journal(after)?.day == "2027-01-16")
  #expect(try gateway.database.journal(back)?.day == "2027-01-16")
}

// MARK: Settlement through the gateway

/// Each request is settled as its end is recorded, and logged: a reply that came to its end charged its usage, or
/// its reservation when that is unknown or on a model with no price, or cut; one whose head had an error status,
/// whatever its end, and one never sent, charged nothing; one that may have reached the provider, its reservation.
@Test(.timeLimit(.minutes(1))) func eachEndIsSettledByTheChargeTable() async throws {
  let scene = try GatewayScene()
  let usage = Data(stream().utf8)
  let scripts: [(FakeTransport.Script, end: ModelRequestEnd, settlement: String, charged: Int64)] = [
    (.reply(status: 200, headers: [:], chunks: [usage]), .completed, "usage", 500),
    (
      .reply(status: 200, headers: [:], chunks: [Data((messageStart() + messageDelta()).utf8)]),
      .completed, "reservation", tenth
    ),
    (completedReply, .completed, "reservation", tenth),
    (
      .reply(
        status: 200, headers: [:], chunks: [Data(stream(start: messageStart(model: "model-other")).utf8)]),
      .completed, "reservation", tenth
    ),
    (
      .reply(status: 529, headers: [:], chunks: [Data(#"{"type":"error"}"#.utf8)]), .completed, "none", 0
    ),
    (.notSent, .upstreamUnreachable, "none", 0),
    (.unreachable, .upstreamUnreachable, "reservation", tenth),
    (
      .reply(status: 200, headers: [:], chunks: [usage.prefix(40)], error: URLError(.networkConnectionLost)),
      .upstreamCut, "reservation", tenth
    ),
    (
      .reply(
        status: 529, headers: [:], chunks: [Data(#"{"type":"#.utf8)], error: URLError(.networkConnectionLost)),
      .upstreamCut, "none", 0
    ),
  ]
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(), transport: FakeTransport(scripts.map(\.0)),
    routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  var ids: [UUID] = []
  for script in scripts {
    let id = try gateway.start(try scene.start()).get()
    #expect(try await gateway.readToEnd(id).end == script.end)
    _ = try await gateway.ended(id)
    let row = try gateway.database.journal(id)
    #expect(row?.settlement == script.settlement, "\(script.0)")
    #expect(row?.charged == script.charged, "\(script.0)")
    ids.append(id)
  }
  #expect(try gateway.database.journal(ids[0])?.model == "model-large")
  #expect(try gateway.database.journal(ids[0])?.tokens == [1_000, 500, 0, 0])
  #expect(try gateway.database.journal(ids[1])?.tokens == nil)
  #expect(try gateway.database.journal(ids[3])?.model == "model-other")
  #expect(try gateway.database.journal(ids[2])?.tokens == nil)
  let settled = scene.log.entries("model_request_settled")
  #expect(settled.map { $0.metadata["basis"]?.description } == scripts.map(\.settlement))
  #expect(settled.map { $0.metadata["charged"]?.description } == scripts.map { "\($0.charged)" })
  let unpriced = scene.log.entries("model_usage_unpriced")
  #expect(unpriced.count == 1)
  #expect(unpriced.first?.level == .warning)
  #expect(unpriced.first?.metadata["model"]?.description == "model-other")
  #expect(unpriced.first?.metadata["request_id"]?.description == ModelRequests.text(of: ids[3]))
  #expect(try gateway.database.inconsistent == 0)
  #expect(
    gateway.metrics.series(MetricCatalog.modelSettlementsTotal) == [
      ["basis": "usage"]: 1, ["basis": "reservation"]: 5, ["basis": "none"]: 3,
    ])
  #expect(
    gateway.metrics.series(MetricCatalog.modelChargedMicrousdTotal) == [
      ["basis": "usage"]: 500, ["basis": "reservation"]: Double(5 * tenth), ["basis": "none"]: 0,
    ])
  #expect(gateway.metrics.value(MetricCatalog.modelReleasedMicrousdTotal) == Double(tenth - 500 + 3 * tenth))
  #expect(
    gateway.metrics.series(MetricCatalog.modelTokensTotal) == [
      ["kind": "input"]: 2_000, ["kind": "output"]: 1_000, ["kind": "cache_write"]: 0,
      ["kind": "cache_read"]: 0,
    ])
  #expect(gateway.metrics.value(MetricCatalog.modelUnpricedRepliesTotal) == 1)
  #expect(gateway.metrics.value(MetricCatalog.alertsTotal, ["alert": "model_unpriced_model"]) == 1)
  #expect(
    scene.log.entries("model_unpriced_model").map { $0.metadata["model"]?.description } == ["model-other"])
}

/// A cancel of a request handed to the provider, and an abandoned one, charge the reservation: a cancel only ever
/// lowers what the provider bills, never what the budgets count.
@Test(.timeLimit(.minutes(1))) func aCancelOrAnAbandonChargesTheReservation() async throws {
  let scene = try GatewayScene()
  let transport = FakeTransport([.endless(status: 200), .endless(status: 200)])
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(), transport: transport, routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  let canceled = try gateway.start(try scene.start()).get()
  while transport.requests.count < 1 { try await Task.sleep(for: .milliseconds(1)) }
  _ = gateway.requests.cancel(ModelRequests.text(of: canceled), by: Fleet.laptop)
  #expect(try await gateway.ended(canceled) == "canceled")
  #expect(try gateway.database.journal(canceled)?.settlement == "reservation")
  #expect(try gateway.database.journal(canceled)?.charged == tenth)
  let abandoned = try gateway.start(try scene.start()).get()
  while transport.requests.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
  scene.clock.advance(by: TimeInterval(GatewaySettings().modelReplyAbandonSeconds + 1))
  gateway.requests.sweep()
  #expect(try await gateway.ended(abandoned) == "abandoned")
  #expect(try gateway.database.journal(abandoned)?.charged == tenth)
}

/// A restart settles what its last run left running at the reservation, and the end that run records after it
/// A reply whose head had an error status is charged nothing whatever its end: canceled or abandoned once its head
/// came, as a 2xx one is charged its reservation.
@Test(.timeLimit(.minutes(1))) func anErrorReplyIsChargedNothingWhateverItsEnd() async throws {
  let scene = try GatewayScene()
  let scripts: [FakeTransport.Script] = [.endless(status: 500), .endless(status: 200), .endless(status: 503)]
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(), transport: FakeTransport(scripts), routes: try tenthRoutes
  )
  defer { gateway.requests.endAll(because: .stopped) }
  func headCame(_ id: UUID) async throws {
    for _ in 0..<500 {
      let read = try await gateway.requests.read(
        ModelRequests.text(of: id), from: 0, waiting: 0, by: Fleet.laptop
      )
      .get()
      if read.upstream != nil { return }
      try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("no head")
  }
  var ids: [UUID] = []
  for _ in 0..<2 {
    let id = try gateway.start(try scene.start()).get()
    try await headCame(id)
    _ = try gateway.requests.cancel(ModelRequests.text(of: id), by: Fleet.laptop).get()
    #expect(try await gateway.ended(id) == "canceled")
    ids.append(id)
  }
  let abandoned = try gateway.start(try scene.start()).get()
  try await headCame(abandoned)
  scene.clock.advance(by: TimeInterval(GatewaySettings().modelReplyAbandonSeconds + 1))
  gateway.requests.sweep()
  #expect(try await gateway.ended(abandoned) == "abandoned")
  ids.append(abandoned)
  #expect(try ids.map { try gateway.database.journal($0)?.settlement } == ["none", "reservation", "none"])
  #expect(try ids.map { try gateway.database.journal($0)?.charged } == [0, tenth, 0])
}

/// A cancel once the request was handed to the transport charges the reservation, even when the transport, stopped
/// while it connects, then reports no byte of it sent: the cancel ended it first, while it might have been sent.
@Test(.timeLimit(.minutes(1))) func aCancelWhileConnectingChargesTheReservation() async throws {
  let scene = try GatewayScene()
  let transport = FakeTransport([.notSentOnceStopped])
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(), transport: transport, routes: try tenthRoutes)
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  while transport.requests.count < 1 { try await Task.sleep(for: .milliseconds(1)) }
  _ = try gateway.requests.cancel(ModelRequests.text(of: id), by: Fleet.laptop).get()
  #expect(try await gateway.ended(id) == "canceled")
  #expect(try gateway.database.journal(id)?.settlement == "reservation")
  #expect(try gateway.database.journal(id)?.charged == tenth)
}

/// changes nothing: the first settlement stands, with its end.
@Test(.timeLimit(.minutes(1))) func aRestartsSettlementStandsAgainstTheEndTheRunBeforeRecords() async throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let (gate, replied) = (Gate(), Gate())
  let before = try scene.gateway(
    on: database, settings: budgeted(),
    transport: FakeTransport([.reply(status: 200, headers: [:], chunks: [Data(stream().utf8)])], gate: gate),
    routes: try tenthRoutes, requestInterleaving: ModelRequests.Interleaving(afterReply: { replied.open() }))
  let id = try before.start(try scene.start()).get()
  while before.transport.requests.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
  let restarted = try scene.gateway(on: database, settings: budgeted(), routes: try tenthRoutes)
  defer { restarted.requests.endAll(because: .stopped) }
  #expect(try database.journal(id)?.settlement == "reservation")
  gate.open()
  while !replied.isOpen { try await Task.sleep(for: .milliseconds(1)) }
  #expect(try before.row(id)?.state == "shutdown")
  #expect(try database.journal(id)?.settlement == "reservation")
  #expect(try database.journal(id)?.charged == tenth)
  #expect(try database.inconsistent == 0)
  #expect(restarted.metrics.series(MetricCatalog.modelSettlementsTotal) == [["basis": "reservation"]: 1])
  #expect(
    restarted.metrics.series(MetricCatalog.modelChargedMicrousdTotal) == [
      ["basis": "reservation"]: Double(tenth)
    ])
  #expect(restarted.metrics.series(MetricCatalog.modelReleasedMicrousdTotal).isEmpty)
  #expect(before.metrics.series(MetricCatalog.modelSettlementsTotal).isEmpty)
}

/// A request in no journal, as one committed before the journal was added, logs its end and no settlement.
@Test(.timeLimit(.minutes(1))) func aRequestInNoJournalLogsNoSettlement() throws {
  let scene = try GatewayScene()
  let gate = Gate()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(), transport: FakeTransport([], gate: gate))
  defer { gate.open() }
  let unjournaled = try gateway.start(try scene.start()).get()
  try gateway.database.withConnection { try $0.run("DELETE FROM model_usage") }
  let journaled = try gateway.start(try scene.start()).get()
  gateway.requests.endAll(because: .stopped)
  func logged(_ message: String) -> Set<String> {
    Set(scene.log.entries(message).compactMap { $0.metadata["request_id"]?.description })
  }
  #expect(logged("model_request_ended") == Set([unjournaled, journaled].map(ModelRequests.text(of:))))
  #expect(logged("model_request_settled") == [ModelRequests.text(of: journaled)])
}

/// Every request a stop ends is settled with its end, in the same transaction: none is left ended and reserved. Each
/// is counted once, though its provider's task asks to record its end again once the stop let go of it.
@Test(.timeLimit(.minutes(1))) func aStopSettlesEveryRequestItEnds() async throws {
  let scene = try GatewayScene()
  let (gate, replies) = (Gate(), Counter())
  let transport = FakeTransport([], gate: gate)
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: budgeted(), transport: transport, routes: try tenthRoutes,
    requestInterleaving: ModelRequests.Interleaving(afterReply: { replies.add() }))
  defer { gate.open() }
  let ids = try (0..<3).map { _ in try gateway.start(try scene.start()).get() }
  while transport.requests.count < 3 { try await Task.sleep(for: .milliseconds(1)) }
  gateway.requests.endAll(because: .stopped)
  for id in ids {
    #expect(try await gateway.ended(id) == "shutdown")
    #expect(try gateway.database.journal(id)?.settlement == "reservation")
  }
  gate.open()
  while replies.count < 3 { try await Task.sleep(for: .milliseconds(1)) }
  #expect(try gateway.database.inconsistent == 0)
  #expect(gateway.metrics.series(MetricCatalog.modelSettlementsTotal) == [["basis": "reservation"]: 3])
  #expect(
    gateway.metrics.series(MetricCatalog.modelChargedMicrousdTotal) == [
      ["basis": "reservation"]: Double(3 * tenth)
    ])
  #expect(gateway.metrics.value(MetricCatalog.modelReleasedMicrousdTotal) == 0)
}

/// A point in a start where a test runs something of its own, set once the gateway it runs in exists, and run once.
private final class Once: Sendable {
  private let action = Mutex<(@Sendable () -> Void)?>(nil)

  func set(_ run: @escaping @Sendable () -> Void) { action.withLock { $0 = run } }

  func run() {
    let run = action.withLock { action -> (@Sendable () -> Void)? in
      defer { action = nil }
      return action
    }
    run?()
  }
}

extension Result {
  fileprivate var isFailure: Bool { !isSuccess }
}
