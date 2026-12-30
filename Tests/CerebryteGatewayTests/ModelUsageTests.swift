import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

// Reading the usage journal (docs/spec/gateway.md, "Reading the journal"): `getModelUsage` answers one identity's
// totals or the gateway's, from the earliest day the journal keeps, to a peer whose `model.usage.read` grant covers
// them, `own` its own identity's alone.

/// The scene's roster with `model.usage.read` given to the laptop scoped `own`, to the phone unscoped, and to the
/// tablet by a grant that needs presence.
private func readers(in scene: GatewayScene) throws -> [VerifiedRoster] {
  let roles = [
    ("usage-own", GrantScope(own: true), GrantCondition.none), ("usage-all", GrantScope(), .none),
    ("usage-present", GrantScope(), .device),
  ]
  let granted = try scene.fleet.successor(of: scene.roster) { document in
    document.roles += roles.map { name, scope, condition in
      RosterRole(
        name: name, builtin: false,
        grants: [Grant(permission: "model.usage.read", scope: scope, condition: condition)])
    }
    GatewayScene.bind(&document, Fleet.laptop, GatewayScene.binding("usage-own"))
    GatewayScene.bind(&document, Fleet.phone, GatewayScene.binding("usage-all"))
    GatewayScene.bind(&document, GatewayScene.tablet, GatewayScene.binding("usage-present"))
  }
  return [scene.fleet.roster, scene.roster, granted]
}

/// A decision on `model.usage.read`, as the gateway counts it.
private func decision(_ result: String, _ reason: String) -> [String: String] {
  ["verifier": "gateway", "permission": "model.usage.read", "result": result, "reason": reason]
}

extension DeviceSession {
  /// The usage the gateway answers this query, or its refusal.
  func usage(
    _ scope: String?, identity: String? = nil, from: String? = "2027-01-01", to: String? = "2027-01-31"
  ) async throws -> Result<Components.Schemas.ModelUsage, ListingRefusal> {
    switch try await api.getModelUsage(query: .init(scope: scope, identity: identity, from: from, to: to)) {
    case .ok(let ok): return .success(try ok.body.json)
    case .default(let status, let problem):
      return .failure(ListingRefusal(status, try problem.body.json.reason))
    }
  }
}

extension Database {
  /// Journals a request by `peer` on `day`, `YYYY-MM-DD`, at its first second, settled as `settlement` at
  /// `charged`, or running when `reserved`.
  func journal(
    day: String, by peer: String = Fleet.laptop, settlement: String = "usage", charged: Int64 = 0,
    reservation: Int64 = 10_000_000
  ) throws {
    let start = try #require(UsagePeriod.start(ofDay: day))
    try withConnection { connection in
      try connection.run(
        """
        INSERT INTO model_usage
          (signer, unique_id, route, object, started_at, day, month, reservation, settlement, charged, ended_at)
        VALUES (?1, randomblob(16), 'claude-opus', x'00', ?6, ?2, substr(?2, 1, 7), ?5, ?3, ?4,
          CASE ?3 WHEN 'reserved' THEN NULL ELSE ?6 END)
        """, .text(peer), .text(day), .text(settlement), .integer(charged), .integer(reservation),
        .integer(start))
    }
  }
}

// MARK: Who may read

/// A grant scoped `own` reads its own identity's usage, named or not, and no other identity's or the fleet's; each
/// decision that settles the answer is counted under `model.usage.read`.
@Test(.timeLimit(.minutes(1))) func anOwnGrantReadsItsOwnIdentityAlone() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let laptop = try scene.device(
    Fleet.laptop, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await laptop.usage("identity").isSuccess)
  #expect(try await laptop.usage("identity", identity: Fleet.laptop).isSuccess)
  #expect(
    try await laptop.usage("identity", identity: Fleet.phone) == .failure(ListingRefusal(403, "out_of_scope"))
  )
  #expect(try await laptop.usage("fleet") == .failure(ListingRefusal(403, "out_of_scope")))
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      decision("allowed", "none"): 2, decision("denied", "out_of_scope"): 2,
    ])
}

/// An unscoped grant reads any identity's usage and the fleet's.
@Test(.timeLimit(.minutes(1))) func anUnscopedGrantReadsEveryIdentityAndTheFleet() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.usage("identity").isSuccess)
  #expect(try await phone.usage("identity", identity: Fleet.laptop).isSuccess)
  #expect(try await phone.usage("fleet").isSuccess)
  #expect(gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [decision("allowed", "none"): 3])
}

/// With no binding to `model.usage.read`, a read is refused `permission_not_granted` before its query is read; with a
/// grant that needs presence, which a session never carries, `presence_required`.
@Test(.timeLimit(.minutes(1))) func aPeerWithNoGrantASessionMeetsIsRefused() async throws {
  let bare = try GatewayScene()
  let ungranted = try bare.gateway(on: try bare.enrolled())
  let laptop = try bare.device(Fleet.laptop, carrier: InProcessGatewayCarrier(ungranted.sessions))
  #expect(try await laptop.usage("identity") == .failure(ListingRefusal(403, "permission_not_granted")))
  #expect(try await laptop.usage("nonsense") == .failure(ListingRefusal(403, "permission_not_granted")))
  #expect(
    ungranted.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      decision("denied", "permission_not_granted"): 2
    ])
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let tablet = try scene.device(
    GatewayScene.tablet, key: scene.tabletKey, chain: chain,
    carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await tablet.usage("identity") == .failure(ListingRefusal(403, "presence_required")))
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [decision("denied", "presence_required"): 1])
}

/// A query that breaks a rule is refused 400 `invalid_query`, with the rule as its detail, and is never evaluated: a
/// scope that is neither, a fleet that names an identity, an identity that is no roster id, a day not in the form or
/// not in the calendar, a window backwards or spanning more than 400 days, both counted. One spanning exactly 400 is
/// read.
@Test(.timeLimit(.minutes(1))) func aQueryThatBreaksARuleIsRefused() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  let refused: [(String, String?, String, String)] = [
    ("devices", nil, "2027-01-01", "2027-01-01"), ("fleet", Fleet.laptop, "2027-01-01", "2027-01-01"),
    ("identity", "Not A Token", "2027-01-01", "2027-01-01"), ("identity", nil, "2027-1-01", "2027-01-01"),
    ("identity", nil, "2027-02-29", "2027-03-01"), ("identity", nil, "2027-01-01", "20270101"),
    ("identity", nil, "+027-01-01", "2027-01-01"), ("identity", nil, "2027-01-02", "2027-01-01"),
    ("fleet", nil, "2025-12-01", "2027-01-05"),
  ]
  for (scope, identity, from, to) in refused {
    #expect(
      try await phone.usage(scope, identity: identity, from: from, to: to)
        == .failure(ListingRefusal(400, "invalid_query")), "\(scope) \(identity ?? "-") \(from) \(to)")
  }
  #expect(gateway.metrics.series(MetricCatalog.authzDecisionsTotal).isEmpty)
  #expect(try await phone.usage("fleet", from: "2025-12-01", to: "2027-01-04").isSuccess)
  #expect(try await phone.usage("fleet", from: "2027-01-01", to: "2027-01-01").isSuccess)
}

/// Each rule's detail names what the query breaks.
@Test(.timeLimit(.minutes(1))) func eachRefusedQueryNamesTheRuleItBreaks() {
  func detail(_ scope: String, _ identity: String?, _ from: String, _ to: String) -> String? {
    do {
      _ = try UsageQuery(scope: scope, identity: identity, from: from, to: to, peer: Fleet.laptop, at: 0)
      return nil
    } catch {
      guard case .invalidQuery(let detail) = error else { return "\(error)" }
      return detail
    }
  }
  #expect(detail("all", nil, "2027-01-01", "2027-01-01") == "scope must be identity or fleet")
  #expect(detail("fleet", "phone", "2027-01-01", "2027-01-01") == "a fleet query names no identity")
  #expect(detail("identity", "", "2027-01-01", "2027-01-01") == "identity must be a roster id")
  #expect(detail("identity", nil, "2027-13-01", "2027-01-01") == "from and to must be UTC days, YYYY-MM-DD")
  #expect(
    detail("identity", nil, "2027-01-02", "2027-01-01")
      == "from must be no later than to, spanning at most 400 days, both counted")
}

/// An identity query that names none reads the peer's own requests.
@Test(.timeLimit(.minutes(1))) func anIdentityQueryThatNamesNoneIsThePeers() throws {
  let query = try UsageQuery(
    scope: "identity", identity: nil, from: "2027-01-01", to: "2027-01-01", peer: Fleet.laptop, at: 0)
  #expect(query.scope == .identity(Fleet.laptop))
  #expect(query.isOwn(by: Fleet.laptop))
  #expect(!query.isOwn(by: Fleet.phone))
}

/// A query without `scope` is `identity`'s; without `from` it reads from the first day of the UTC month of now, and
/// without `to` to its day. A `to` before the month without `from` is backwards.
@Test(.timeLimit(.minutes(1))) func aQueryWithoutItsParametersTakesTheirDefaults() throws {
  let now = try #require(UsagePeriod.start(ofDay: "2027-03-17")) + 3_600
  let query = try UsageQuery(scope: nil, identity: nil, from: nil, to: nil, peer: Fleet.laptop, at: now)
  #expect((query.scope, query.from, query.to) == (.identity(Fleet.laptop), "2027-03-01", "2027-03-17"))
  #expect(
    try UsageQuery(scope: nil, identity: Fleet.phone, from: nil, to: nil, peer: Fleet.laptop, at: now)
      .scope == .identity(Fleet.phone))
  let fleet = try UsageQuery(
    scope: "fleet", identity: nil, from: "2027-02-10", to: nil, peer: Fleet.laptop, at: now)
  #expect((fleet.scope, fleet.from, fleet.to) == (.fleet, "2027-02-10", "2027-03-17"))
  let ending = try UsageQuery(
    scope: nil, identity: nil, from: nil, to: "2027-03-31", peer: Fleet.laptop, at: now)
  #expect((ending.from, ending.to) == ("2027-03-01", "2027-03-31"))
  #expect(
    throws: GatewayProblem.invalidQuery(
      detail: "from must be no later than to, spanning at most 400 days, both counted")
  ) {
    try UsageQuery(scope: nil, identity: nil, from: nil, to: "2027-02-28", peer: Fleet.laptop, at: now)
  }
}

/// A query missing any of `scope`, `from` and `to`, or all of them, is answered with their defaults, never refused for
/// a missing parameter: the current month to the current day, of the peer's own identity.
@Test(.timeLimit(.minutes(1))) func aQueryMissingItsParametersIsAnswered() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  var settings = GatewaySettings()
  settings.modelUsageReadsPerMinute = GatewaySettings.modelUsageReadsPerMinuteRange.upperBound
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), settings: settings)
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  let period = UsagePeriod(at: scene.clock.unixSeconds)
  try gateway.database.journal(day: period.day, by: Fleet.phone, charged: 3)
  try gateway.database.journal(day: period.month + "-01", by: Fleet.phone, charged: 5)
  try gateway.database.journal(day: period.day, by: Fleet.laptop, charged: 7)
  try gateway.database.journal(day: period.month(before: 1) + "-28", by: Fleet.phone, charged: 11)
  let own = try await phone.usage(nil, from: nil, to: nil).get()
  #expect(own.days.map(\.charged).reduce(0, +) == 8)
  #expect(own.months.map(\.month) == [period.month])
  #expect(own.months.first?.charged == 8)
  let (first, today) = (period.month + "-01", period.day)
  for query in [
    "", "?scope=fleet", "?from=\(first)", "?to=\(today)", "?scope=fleet&from=\(first)",
    "?scope=fleet&to=\(today)",
    "?from=\(first)&to=\(today)", "?identity=\(Fleet.laptop)",
  ] {
    let response = try await phone.client.send(SessionRequest(method: "GET", path: "/model/usage" + query))
    #expect(response.status == 200, "\(query)")
  }
  #expect(try await phone.usage("fleet", from: nil, to: nil).get().months.first?.charged == 15)
}

/// Past `model_usage_reads_per_minute` a read its grant allows is refused 429 `rate_limited`, before the journal is
/// read; a read refused for anything else spends none. Each identity has its own, a minute's worth at once, coming
/// back one every 60 / the rate seconds.
@Test(.timeLimit(.minutes(1))) func aReadPastItsRateIsRefused() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  var settings = GatewaySettings()
  settings.modelUsageReadsPerMinute = 2
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), settings: settings)
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  let laptop = try scene.device(
    Fleet.laptop, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  let limited = ListingRefusal(429, "rate_limited")
  #expect(try await phone.usage("fleet").isSuccess)
  #expect(
    try await phone.usage("fleet", from: "2027-01-02", to: "2027-01-01")
      == .failure(ListingRefusal(400, "invalid_query")))
  #expect(try await phone.usage("fleet").isSuccess)
  try gateway.database.withConnection { connection in
    try connection.execute("CREATE TEMP VIEW model_usage AS SELECT 1 AS unreadable")
  }
  #expect(try await phone.usage("fleet") == .failure(limited))
  #expect(try await laptop.usage("fleet") == .failure(ListingRefusal(403, "out_of_scope")))
  try gateway.database.withConnection { try $0.execute("DROP VIEW temp.model_usage") }
  #expect(try await laptop.usage("identity").isSuccess)
  #expect(try await laptop.usage("identity").isSuccess)
  #expect(try await laptop.usage("identity") == .failure(limited))
  scene.clock.advance(by: 29)
  #expect(try await phone.usage("fleet") == .failure(limited))
  scene.clock.advance(by: 1)
  #expect(try await phone.usage("fleet").isSuccess)
  #expect(try await phone.usage("fleet") == .failure(limited))
}

/// A roster past its bound for other work is refused 503 `roster_stale` before any grant is read, and a journal
/// that cannot be read 503 `store_unavailable`, after the grant is.
@Test(.timeLimit(.minutes(1))) func aStaleRosterOrAnUnreadableJournalIsRefused() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain))
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  try gateway.database.withConnection { connection in
    try connection.execute("CREATE TEMP VIEW model_usage AS SELECT 1 AS unreadable")
  }
  #expect(try await phone.usage("fleet") == .failure(ListingRefusal(503, "store_unavailable")))
  #expect(gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [decision("allowed", "none"): 1])
  try gateway.database.withConnection { try $0.execute("DROP VIEW temp.model_usage") }
  #expect(try await phone.usage("fleet").isSuccess)
}

/// Each read is counted once in `model_usage_reads_total`, under the one result its path gives: `served`; `denied`
/// for a grant a session does not meet and for one that does not cover the query; `invalid`; `unavailable`;
/// `rate_limited`; and `roster_stale`. A read refused before a grant is evaluated makes no decision, and every read
/// past the grant one `allowed`.
@Test(.timeLimit(.minutes(1))) func eachReadIsCountedOnceUnderItsResult() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  var settings = GatewaySettings()
  settings.modelUsageReadsPerMinute = 1
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), settings: settings)
  scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound - 100))
  let carrier = InProcessGatewayCarrier(gateway.sessions)
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: carrier)
  let laptop = try scene.device(Fleet.laptop, chain: chain, carrier: carrier)
  let tablet = try scene.device(GatewayScene.tablet, key: scene.tabletKey, chain: chain, carrier: carrier)
  var counted: [[String: String]: Double] = [:]
  func expectCounted(_ result: String, sourceLocation: SourceLocation = #_sourceLocation) {
    counted[["result": result], default: 0] += 1
    #expect(
      gateway.metrics.series(MetricCatalog.modelUsageReadsTotal) == counted, sourceLocation: sourceLocation)
  }
  #expect(try await phone.usage("fleet").isSuccess)
  expectCounted("served")
  #expect(try await tablet.usage("identity") == .failure(ListingRefusal(403, "presence_required")))
  expectCounted("denied")
  #expect(try await laptop.usage("fleet") == .failure(ListingRefusal(403, "out_of_scope")))
  expectCounted("denied")
  #expect(try await phone.usage("everyone") == .failure(ListingRefusal(400, "invalid_query")))
  expectCounted("invalid")
  try gateway.database.withConnection { connection in
    try connection.execute("CREATE TEMP VIEW model_usage AS SELECT 1 AS unreadable")
  }
  #expect(try await laptop.usage("identity") == .failure(ListingRefusal(503, "store_unavailable")))
  expectCounted("unavailable")
  try gateway.database.withConnection { try $0.execute("DROP VIEW temp.model_usage") }
  #expect(try await phone.usage("fleet") == .failure(ListingRefusal(429, "rate_limited")))
  expectCounted("rate_limited")
  scene.clock.advance(by: 101)
  #expect(try await phone.usage("fleet") == .failure(ListingRefusal(503, "roster_stale")))
  expectCounted("roster_stale")
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      decision("allowed", "none"): 3, decision("denied", "presence_required"): 1,
      decision("denied", "out_of_scope"): 1,
    ])
}

/// A read refused `rate_limited` is logged `model_usage_reads_rate_limited`, a notice with its peer and the seconds
/// until it may read again, at most once a minute for each identity, and counted every time.
@Test(.timeLimit(.minutes(1))) func aRateLimitedReadIsLoggedOnceAMinuteForEachIdentity() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  var settings = GatewaySettings()
  settings.modelUsageReadsPerMinute = 1
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), settings: settings)
  let carrier = InProcessGatewayCarrier(gateway.sessions)
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: carrier)
  let laptop = try scene.device(Fleet.laptop, chain: chain, carrier: carrier)
  let limited = ListingRefusal(429, "rate_limited")
  #expect(try await phone.usage("fleet").isSuccess)
  #expect(try await phone.usage("fleet") == .failure(limited))
  #expect(try await phone.usage("fleet") == .failure(limited))
  #expect(try await laptop.usage("identity").isSuccess)
  #expect(try await laptop.usage("identity") == .failure(limited))
  scene.clock.advance(by: 59)
  #expect(try await phone.usage("fleet") == .failure(limited))
  scene.clock.advance(by: 1)
  #expect(try await phone.usage("fleet").isSuccess)
  #expect(try await phone.usage("fleet") == .failure(limited))
  let logged = scene.log.entries("model_usage_reads_rate_limited")
  #expect(
    logged.map { [$0.metadata["peer"]?.description, $0.metadata["retry_after_seconds"]?.description] } == [
      [Fleet.phone, "60"], [Fleet.laptop, "60"], [Fleet.phone, "60"],
    ])
  #expect(logged.allSatisfy { $0.level == .notice })
  #expect(
    gateway.metrics.series(MetricCatalog.modelUsageReadsTotal) == [
      ["result": "served"]: 3, ["result": "rate_limited"]: 5,
    ])
}

// MARK: What is read

/// The report's totals are the journal's: each day of the window with a request, each month it touches whole, what
/// was charged by settled requests and what running ones reserve, for the identity's requests alone or for every
/// device's. Days and months with no request are left out.
@Test(.timeLimit(.minutes(1))) func theTotalsAreTheJournals() throws {
  let database = try inMemoryGatewayDatabase()
  try database.journal(day: "2026-12-31", charged: 7)
  try database.journal(day: "2027-01-02", charged: 5)
  try database.journal(day: "2027-01-02", settlement: "reservation", charged: 30, reservation: 30)
  try database.journal(day: "2027-01-02", settlement: "reserved", reservation: 40)
  try database.journal(day: "2027-01-02", by: Fleet.phone, charged: 11)
  try database.journal(day: "2027-01-14", by: Fleet.phone, settlement: "reserved", reservation: 13)
  try database.journal(day: "2027-01-20", settlement: "none")
  let usage = ModelUsage(database: database, settings: GatewaySettings())
  func totals(_ requests: Int64, _ charged: Int64, _ running: Int64) -> UsageReport.Totals {
    UsageReport.Totals(requests: requests, charged: charged, running: running)
  }
  func report(_ scope: UsageQuery.Scope, _ from: String, _ to: String) throws -> UsageReport {
    let name = scope == .fleet ? "fleet" : "identity"
    let identity: String? = if case .identity(let identity) = scope { identity } else { nil }
    return try usage.report(
      try UsageQuery(scope: name, identity: identity, from: from, to: to, peer: Fleet.agent, at: 0),
      at: Fleet.start)
  }
  let laptop = try report(.identity(Fleet.laptop), "2027-01-02", "2027-01-14")
  #expect(laptop.retainedFrom == "2026-01-01")
  #expect(laptop.days.map(\.name) == ["2027-01-02"])
  #expect(laptop.days.map(\.totals) == [totals(3, 35, 40)])
  #expect(laptop.months.map(\.name) == ["2027-01"])
  #expect(laptop.months.map(\.totals) == [totals(4, 35, 40)])
  let fleet = try report(.fleet, "2026-12-31", "2027-01-14")
  #expect(fleet.days.map(\.name) == ["2026-12-31", "2027-01-02", "2027-01-14"])
  #expect(fleet.days.map(\.totals) == [totals(1, 7, 0), totals(4, 46, 40), totals(1, 0, 13)])
  #expect(fleet.months.map(\.name) == ["2026-12", "2027-01"])
  #expect(fleet.months.map(\.totals) == [totals(1, 7, 0), totals(6, 46, 53)])
  let phone = try report(.identity(Fleet.phone), "2027-01-15", "2027-01-31")
  #expect(phone.days.isEmpty)
  #expect(phone.months.map(\.totals) == [totals(2, 11, 13)])
  let nobody = try report(.identity(Fleet.linux), "2026-12-01", "2027-01-31")
  #expect(nobody.days.isEmpty && nobody.months.isEmpty)
}

/// The window is read from the first day of the earliest month the journal keeps at the earliest, by guarded time,
/// so a row a sweep has yet to let go of is never read, and that day is answered; its last day is as asked.
@Test(.timeLimit(.minutes(1)), arguments: [(13, "2026-01-01"), (1, "2027-01-01")])
func theWindowIsClippedToTheRetention(months: Int64, retainedFrom: String) throws {
  let database = try inMemoryGatewayDatabase()
  for day in ["2025-12-31", "2026-01-01", "2026-12-31", "2027-01-01", "2027-02-01"] {
    try database.journal(day: day, charged: 1)
  }
  var settings = GatewaySettings()
  settings.modelUsageRetentionMonths = months
  let usage = ModelUsage(database: database, settings: settings)
  for scope in ["identity", "fleet"] {
    let report = try usage.report(
      try UsageQuery(
        scope: scope, identity: nil, from: "2025-12-01", to: "2027-01-01", peer: Fleet.laptop, at: 0),
      at: Fleet.start)
    #expect(report.retainedFrom == retainedFrom)
    let days = ["2026-01-01", "2026-12-31", "2027-01-01"].filter { $0 >= retainedFrom }
    #expect(report.days.map(\.name) == days, "\(scope)")
    #expect(report.months.map(\.name) == Array(Set(days.map { String($0.prefix(7)) })).sorted(), "\(scope)")
    let before = try usage.report(
      try UsageQuery(
        scope: scope, identity: nil, from: "2025-01-01", to: "2025-12-31", peer: Fleet.laptop, at: 0),
      at: Fleet.start)
    #expect(before.days.isEmpty && before.months.isEmpty, "\(scope)")
  }
}

/// Each budget of the scope is answered as a start is checked against it now: every settled request at its charge
/// and every running one at its reservation, its limit in millionths of a USD, absent when it is unlimited, and when
/// it resets. An identity's are its day and month, the fleet's its month.
@Test(.timeLimit(.minutes(1))) func eachBudgetIsAnsweredAsAStartIsCheckedAgainstIt() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  var settings = GatewaySettings()
  settings.modelBudgetDeviceDailyUSD = 2
  settings.modelBudgetDeviceMonthlyUSD = nil
  settings.modelBudgetFleetMonthlyUSD = 50
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), settings: settings)
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  try gateway.database.journal(day: "2027-01-15", by: Fleet.laptop, charged: 5)
  try gateway.database.journal(day: "2027-01-15", by: Fleet.laptop, settlement: "reserved", reservation: 40)
  try gateway.database.journal(day: "2027-01-03", by: Fleet.laptop, charged: 100)
  try gateway.database.journal(day: "2027-01-03", by: Fleet.phone, charged: 1_000)
  try gateway.database.journal(day: "2026-12-31", by: Fleet.phone, charged: 9_999)
  let period = UsagePeriod(at: scene.clock.unixSeconds)
  let laptop = try await phone.usage("identity", identity: Fleet.laptop).get().budgets
  #expect(laptop.map(\.budget) == ["device_day", "device_month"])
  #expect(laptop.map(\.limit) == [2_000_000, nil])
  #expect(laptop.map(\.charged) == [45, 145])
  #expect(laptop.map(\.resets_at) == [period.dayEnds, period.monthEnds])
  let fleet = try await phone.usage("fleet").get()
  #expect(fleet.budgets.map(\.budget) == ["fleet_month"])
  #expect(fleet.budgets.map(\.limit) == [50_000_000])
  #expect(fleet.budgets.map(\.charged) == [1_145])
  #expect(fleet.budgets.map(\.resets_at) == [period.monthEnds])
  #expect(fleet.days.map(\.running) == [0, 40])
  #expect(fleet.retained_from == "2026-01-01")
}

/// A running request is answered in `running` at its reservation and charged nothing until its end is recorded.
@Test(.timeLimit(.minutes(1))) func aRunningRequestIsAnsweredInRunning() async throws {
  let scene = try GatewayScene()
  let chain = try readers(in: scene)
  let gateway = try scene.gateway(
    on: try scene.enrolled(chain: chain), transport: FakeTransport([], gate: Gate()))
  defer { gateway.requests.endAll(because: .stopped) }
  let phone = try scene.device(Fleet.phone, chain: chain, carrier: InProcessGatewayCarrier(gateway.sessions))
  _ = try gateway.start(try scene.start()).get()
  let reservation = try #require(
    try gateway.database.withConnection { connection in
      try connection.row("SELECT reservation FROM model_usage") { try $0.integer(0) }
    })
  let usage = try await phone.usage("identity", identity: Fleet.laptop).get()
  #expect(usage.days.map(\.requests) == [1])
  #expect(usage.days.map(\.charged) == [0])
  #expect(usage.days.map(\.running) == [reservation])
  #expect(usage.budgets.map(\.charged) == [reservation, reservation])
}

/// Each sum of the report reads an index alone, which holds every column it reads, never a row and its object.
@Test(.timeLimit(.minutes(1))) func eachSumOfTheReportReadsACoveringIndex() throws {
  let signerDays: StaticString = """
    EXPLAIN QUERY PLAN SELECT day, count(*), sum(charged), sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE signer = ?1 AND day BETWEEN ?2 AND ?3 GROUP BY day ORDER BY day
    """
  let signerMonths: StaticString = """
    EXPLAIN QUERY PLAN SELECT substr(day, 1, 7), count(*), sum(charged),
      sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE signer = ?1 AND day BETWEEN ?2 AND ?3 GROUP BY substr(day, 1, 7) ORDER BY 1
    """
  let fleetDays: StaticString = """
    EXPLAIN QUERY PLAN SELECT day, count(*), sum(charged), sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE day BETWEEN ?2 AND ?3 GROUP BY day ORDER BY day
    """
  let fleetMonths: StaticString = """
    EXPLAIN QUERY PLAN SELECT month, count(*), sum(charged), sum(CASE settlement WHEN 'reserved' THEN reservation ELSE 0 END)
    FROM model_usage WHERE month BETWEEN ?2 AND ?3 GROUP BY month ORDER BY month
    """
  let explained: [(StaticString, StaticString)] = [
    (signerDays, ModelUsageRows.signerDays), (signerMonths, ModelUsageRows.signerMonths),
    (fleetDays, ModelUsageRows.fleetDays), (fleetMonths, ModelUsageRows.fleetMonths),
  ]
  for (plan, sum) in explained { #expect(plan.description == "EXPLAIN QUERY PLAN " + sum.description) }
  let database = try inMemoryGatewayDatabase()
  let plans = try database.withConnection { connection throws in
    let signer: [SQLiteValue] = [.text(Fleet.laptop), .text("2026-01-01"), .text("2027-01-31")]
    let fleet: [SQLiteValue] = [.null, .text("2026-01-01"), .text("2027-01-31")]
    return [
      try connection.rows(signerDays, signer) { try $0.text(3) },
      try connection.rows(signerMonths, signer) { try $0.text(3) },
      try connection.rows(fleetDays, fleet) { try $0.text(3) },
      try connection.rows(fleetMonths, [.null, .text("2026-01"), .text("2027-01")]) { try $0.text(3) },
    ]
  }
  #expect(
    plans == [
      ["SEARCH model_usage USING COVERING INDEX model_usage_by_signer_day (signer=? AND day>? AND day<?)"],
      [
        "SEARCH model_usage USING COVERING INDEX model_usage_by_signer_day (signer=? AND day>? AND day<?)",
        "USE TEMP B-TREE FOR GROUP BY",
      ],
      ["SEARCH model_usage USING COVERING INDEX model_usage_by_day (day>? AND day<?)"],
      ["SEARCH model_usage USING COVERING INDEX model_usage_by_month (month>? AND month<?)"],
    ])
}

// MARK: The migration

/// Gateway migration 4 adds only the index of the journal's days: every row journaled before carries on and is read.
/// An older gateway refuses the migrated database as written by a newer engine, and going back is by the snapshot
/// taken before the migration, which loses what was journaled since; migrating again from it adds the index again.
@Test(.timeLimit(.minutes(1))) func theDaysIndexMigrationIsUndoneByItsSnapshot() throws {
  let scene = try GatewayScene()
  let earlier = DatabaseKind(
    name: GatewayDatabase.kind.name, applicationID: GatewayDatabase.applicationID,
    migrations: GatewayDatabase.kind.migrations.filter { !($0.component == "gateway" && $0.version >= 4) })
  let path = scene.directory.path
  func indexes(in database: Database) throws -> [String] {
    try database.withConnection { connection in
      try connection.rows("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'model_usage'")
      {
        try $0.text(0)
      }
    }
  }
  do {
    let database = try StateDatabase.open(earlier, in: path, at: Fleet.start)
    try database.journal(day: "2027-01-15", charged: 3)
    #expect(try indexes(in: database).contains("model_usage_by_day") == false)
  }
  do {
    let migrated = try StateDatabase.open(GatewayDatabase.kind, in: path, at: Fleet.start + 1)
    #expect(try indexes(in: migrated).contains("model_usage_by_day"))
    let report = try ModelUsage(database: migrated, settings: GatewaySettings()).report(
      try UsageQuery(
        scope: "fleet", identity: nil, from: "2027-01-15", to: "2027-01-15", peer: Fleet.laptop, at: 0),
      at: Fleet.start + 1)
    #expect(report.days.map(\.totals.charged) == [3])
    try migrated.journal(day: "2027-01-15", charged: 4)
  }
  #expect(throws: StorageError.schemaNewerThanEngine(component: "gateway", version: 4)) {
    try StateDatabase.open(earlier, in: path, at: Fleet.start + 2)
  }
  let snapshots = try Snapshots.list(GatewayDatabase.kind, in: path)
  #expect(snapshots.count == 1)
  _ = try Snapshots.restore(earlier, in: path, snapshot: snapshots.first, at: Fleet.start + 3)
  do {
    let restored = try StateDatabase.open(earlier, in: path, at: Fleet.start + 4)
    #expect(try indexes(in: restored).contains("model_usage_by_day") == false)
    #expect(try journaled(in: restored) == 1)
  }
  let again = try StateDatabase.open(GatewayDatabase.kind, in: path, at: Fleet.start + 5)
  #expect(try indexes(in: again).contains("model_usage_by_day"))
  #expect(try journaled(in: again) == 1)
}
