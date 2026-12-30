import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// The model requests the gateway runs (docs/spec/gateway.md, "Model requests"): each start checked in the spec's
/// order and committed with its replay record, its reply streamed from the provider into a log of its own, read by
/// offset, canceled, abandoned when no one reads it while it runs, and ended when the peer's grant or the gateway's
/// standing ends. A request holds a place against the capacity of its peer and of the gateway while it runs and, once
/// it ended, until a read gives its end, it is canceled, or the retention has passed since it ended. A reply whose
/// end a read gave is kept for a read again until the retention has passed, under `model_retained_bytes` for every
/// identity's together; a cancel lets go of a reply at once. Each start counts against its peer's starts a minute and
/// the budgets, journaled as it is committed, and each request is settled as its end is recorded
/// (docs/spec/gateway.md, "Budgets" and "Settlement").
final class ModelRequests: Sendable {
  /// The work a start holds the roster to the bound of: a start spends the provider credential and a budget (#336).
  /// The listing, reads and cancels hold it to the bound for other work, as the sessions do
  /// (``GatewayRoster/boundingWork``).
  static let startWork = WorkKind.secretBearing
  /// Seconds after its commit that a request's replay record may be held at most: its object issued up to the clock
  /// tolerance ahead, living up to its lifetime, and recorded to the tolerance past its expiry. No row is let go
  /// sooner after it ended, so every copy that could still pass as a repeat finds it.
  static let replayWindow = ModelRequestObject.maximumLifetime + 2 * SignedObjectVerifier.clockTolerance
  /// The longest a read waits for bytes, in seconds.
  static let longestWait: Int64 = 25
  /// The least time between two answers to reads of one request.
  static let readSpacing: Duration = .milliseconds(250)
  /// Bytes of a reply one read gives at most.
  static let readMaximum = 256 << 10
  /// The least a reply kept for a read again counts against `model_retained_bytes`, so even an empty one counts.
  static let retainedLeast = 1 << 10
  /// How often a waiting read looks at the log again, or, behind another, for its turn.
  static let pollInterval: Duration = .milliseconds(10)

  /// Points where a test runs something of its own, to fix the order of what would otherwise race; nothing outside the
  /// tests sets one.
  struct Interleaving: Sendable {
    /// After a start's provider request was checked, before the peer's starts a minute and capacity.
    var beforeLimits: @Sendable () -> Void = {}
    /// As a start refused at its limits is verified again, once its peer's row shows a copy of it was committed.
    var verifyingCopy: @Sendable () -> Void = {}
    /// After a start took its place against capacity, before its commit and its send.
    var afterClaim: @Sendable () -> Void = {}
    /// As a start is sent, after the roster it is checked against is read, before the request is held.
    var beforeHold: @Sendable () -> Void = {}
    /// When the provider's task is done: it recorded the end it gave, or found the request ended before it sent.
    var afterReply: @Sendable () -> Void = {}
  }

  /// A request by its peer and its object's unique id.
  struct Key: Hashable, Sendable {
    let peer: String
    let requestID: UUID
  }

  /// How a request ended, as its row records it, with the provider's status for the log, and what it is charged.
  private struct Ending: Sendable {
    let end: ModelRequestEnd
    let length: Int
    let status: Int?
    let settlement: Settlement

    /// The end `log` holds; nil while it runs.
    init?(_ log: ModelReplyLog) {
      guard let ending = log.ending else { return nil }
      (end, length, status, settlement) = ending
    }
  }

  /// A reply kept for a read again, once a read gave its end.
  private struct Retention {
    /// What it counts against `model_retained_bytes`: its bytes, and at least ``ModelRequests/retainedLeast``.
    let bytes: Int
    /// When it was kept, against every other: the first kept is the first let go of its identity's.
    let order: Int
  }

  /// A request whose reply the gateway holds.
  private struct Held {
    let route: String
    /// What its start was verified with, recorded with the presence key that signed it, if one did: each later check
    /// of its grant evaluates the roster then with it.
    let evidence: AuthorizationEvidence
    let log: ModelReplyLog
    let task: Task<Void, Never>
    /// On the elapsed clock: when it started, or a read last began or answered.
    var lastRead: Duration
    /// Reads of it waiting now.
    var reading = 0
    /// On the elapsed clock: when its log ended.
    var ended: Duration?
    /// Whether it holds a place against capacity: from its start until a read gives its end, a cancel, or it is let
    /// go.
    var holdsPlace = true
    /// Once a read gave its end, what it counts against `model_retained_bytes`.
    var retention: Retention?
    /// Whether its row records its end.
    var recorded = false
    /// The turns its reads take to answer.
    var turns = ReadTurns()
  }

  /// A reply let go to keep `model_retained_bytes`.
  private struct Eviction {
    let key: Key
    let bytes: Int
  }

  private struct Table {
    var held: [Key: Held] = [:]
    /// Starts each peer has under way, counted against capacity until they are held or refused.
    var claims: [String: Int] = [:]
    /// Held requests that hold a place against capacity, by peer.
    var places: [String: Int] = [:]
    /// What the replies kept for a read again count against `model_retained_bytes`, by peer.
    var retained: [String: Int] = [:]
    /// The ends of requests no longer held whose rows could not record them: reads are given them, and each sweep
    /// records them again, until one does.
    var unrecorded: [Key: Ending] = [:]
    /// The next retention's order.
    var next = 0
    /// False while the gateway is not serving.
    var serving = true
    /// True once the gateway stops: nothing starts again.
    var stopped = false

    func count(of peer: String) -> Int { places[peer, default: 0] + claims[peer, default: 0] }
    var total: Int { places.values.reduce(0, +) + claims.values.reduce(0, +) }

    /// Frees the place `key` holds, if it holds one: once, whatever asks.
    mutating func freePlace(of key: Key) {
      guard held[key]?.holdsPlace == true else { return }
      held[key]?.holdsPlace = false
      Self.lower(&places, key.peer, by: 1)
    }

    /// Lets go of `key`'s log: its place, what it counts against `model_retained_bytes`, its bytes and its head. Its
    /// end and its length stay, for reads, in its row, or here until its row records them.
    mutating func letGo(_ key: Key) {
      freePlace(of: key)
      guard let request = held.removeValue(forKey: key) else { return }
      if let retention = request.retention { Self.lower(&retained, key.peer, by: retention.bytes) }
      if !request.recorded, let ending = Ending(request.log) { unrecorded[key] = ending }
      request.log.letGo()
    }

    /// Keeps `key`'s reply, whose end a read gave, for a read again, then lets go of others until those kept come
    /// to `maximum` at most: first of the identity whose kept replies count the most, the first it kept first. Those
    /// let go.
    mutating func retain(_ key: Key, at elapsed: Duration, within maximum: Int) -> [Eviction] {
      guard held[key]?.retention == nil, let length = held[key]?.log.snapshot.length else { return [] }
      let retention = Retention(bytes: max(length, ModelRequests.retainedLeast), order: next)
      next += 1
      held[key]?.retention = retention
      if held[key]?.ended == nil { held[key]?.ended = elapsed }
      retained[key.peer, default: 0] += retention.bytes
      var evicted: [Eviction] = []
      while retained.values.reduce(0, +) > maximum,
        let peer = retained.max(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key,
        let first = held.filter({ $0.key.peer == peer && $0.value.retention != nil })
          .min(by: { ($0.value.retention?.order ?? 0) < ($1.value.retention?.order ?? 0) })
      {
        evicted.append(Eviction(key: first.key, bytes: first.value.log.snapshot.length))
        letGo(first.key)
      }
      return evicted
    }

    private static func lower(_ counts: inout [String: Int], _ peer: String, by amount: Int) {
      counts[peer, default: 0] -= amount
      if counts[peer] == 0 { counts[peer] = nil }
    }
  }

  private let routes: ModelRoutes
  private let roster: GatewayRoster
  private let clockGuard: ClockGuard
  private let database: Database
  private let verifier: ModelRequestVerifier
  private let upstream: UpstreamClient
  private let settings: GatewaySettings
  private let metrics: MetricRegistry
  private let logger: Logger
  private let interleaving: Interleaving
  private let table = Mutex(Table())
  /// Each identity's starts a minute, in memory only, so a restart makes them whole again.
  private let starts: Mutex<IdentityBudgets>
  private let budgets: BudgetLimits
  private let spending: ModelSpending
  private let lines = Mutex(RecentLines())

  /// Ends every request its last run left running as `shutdown`: its log went with that run, and counts their
  /// settlements, then gauges the journal.
  /// A gateway starts only serving (``GatewayStartup``), so starts are taken from the first.
  init(
    gatewayID: String, routes: ModelRoutes, roster: GatewayRoster, clockGuard: ClockGuard, database: Database,
    upstream: UpstreamClient, settings: GatewaySettings, metrics: MetricRegistry, alerts: AlertSink,
    logger: Logger, interleaving: Interleaving = Interleaving()
  ) throws {
    self.routes = routes
    self.roster = roster
    self.clockGuard = clockGuard
    self.database = database
    verifier = ModelRequestVerifier(
      gatewayID: gatewayID, clock: clockGuard.clock, replayStore: SQLiteReplayStore(database: database))
    self.upstream = upstream
    self.settings = settings
    self.metrics = metrics
    self.logger = logger
    self.interleaving = interleaving
    starts = Mutex(IdentityBudgets(perMinute: settings.modelStartsPerMinute))
    budgets = BudgetLimits(settings)
    spending = ModelSpending(metrics: metrics, alerts: alerts, settings: settings)
    let ended = try ModelRequestRows.endRunning(as: .shutdown, at: now, in: database)
    if ended.requests > 0 {
      logger.info(
        "model_requests_ended",
        metadata: ["reason": "\(Teardown.stopped.rawValue)", "count": "\(ended.requests)"])
    }
    spending.count(ended.settled)
    observeJournal()
  }

  private var now: Int64 { wholeSeconds(clockGuard.clock.now()) }

  // MARK: Start

  /// Starts the request the start body `start` carries for `peer`, naming `version` and `betas`, and answers its id;
  /// a repeat of one committed is answered the same id, and never started again. In this order: the roster within the
  /// bound for secret-bearing work; the request's verification; `model.invoke` for its route, with what its object
  /// proves; the answer to a repeat; the provider request on its route; the peer's starts a minute, unspent;
  /// capacity; then, in one transaction, the reservation against `max_cost` with the replay record, the budgets, the
  /// rows, and the peer's starts a minute, spent. A refusal records nothing, and spends none of the peer's starts. A
  /// copy committed between this one's verification and its commit makes this one a repeat, and it is answered as
  /// one, whether the commit finds it or the starts a minute or capacity refuse this one first.
  func start(
    _ start: Data, version: String, betas: [String], by peer: String
  ) -> Result<UUID, GatewayProblem> {
    let held = roster.held
    guard held.staleness.permits(Self.startWork, at: now) else { return .failure(.rosterStale) }
    let check: ModelRequestCheck
    do {
      check = try verifier.check(
        start, peer: peer, current: held.head, highestEpochSeen: held.highestEpochSeen)
    } catch {
      return .failure(.modelRequest(error))
    }
    let grants = GrantEvaluator(roster: held.head)
    switch check {
    case .repeat(let repeated):
      return answer(repeated, under: grants, by: peer)
    case .new(let checked):
      let decision = grants.evaluate(
        .modelInvoke, by: peer, attributes: RequestAttributes(route: checked.route),
        evidence: checked.evidence,
        at: now)
      if let refusal = settled(decision) { return .failure(refusal) }
      guard let route = routes.routes.first(where: { $0.name == checked.route }) else {
        return .failure(.invalidBody(detail: "unknown_route"))
      }
      let request: ProviderRequest
      do {
        request = try ProviderRequest.checking(checked.body, on: route, version: version, betas: betas)
      } catch {
        return .failure(.invalidBody(detail: error.detail))
      }
      interleaving.beforeLimits()
      if let refusal = startsRefusal(for: peer) ?? claim(for: peer) {
        if let repeated = committedCopy(of: start, checked, under: held, by: peer) {
          return answer(repeated, under: grants, by: peer)
        }
        refused(refusal, by: peer)
        return .failure(refusal)
      }
      interleaving.afterClaim()
      let presence = grants.recording(checked.evidence, by: peer)
      let started = begin(checked, sending: request, on: route, presence: presence, by: peer)
      guard case .failure = started else { return started }
      release(peer)
      if started == .failure(.modelRequest(.object(.replayed))),
        case .repeat(let repeated)? = try? verifier.check(
          start, peer: peer, current: held.head, highestEpochSeen: held.highestEpochSeen)
      {
        return answer(repeated, under: grants, by: peer)
      }
      return started
    }
  }

  /// `start` as the repeat it became, when a copy of it was committed since it was checked as `checked`; nil
  /// otherwise. The copy's row is looked for first, so a start refused before its commit is verified again only when
  /// a copy of the same content was committed, and a start past its limits costs the gateway no second
  /// verification, even one that reuses the unique id of an older request of its peer's with other content.
  private func committedCopy(
    of start: Data, _ checked: CheckedModelRequest, under held: HeldRoster, by peer: String
  ) -> RepeatedModelRequest? {
    let row = try? ModelRequestRows.row(signer: peer, uniqueID: checked.object.header.uniqueID, in: database)
    guard row?.contentHash == checked.object.contentHash else { return nil }
    interleaving.verifyingCopy()
    guard
      case .repeat(let repeated)? = try? verifier.check(
        start, peer: peer, current: held.head, highestEpochSeen: held.highestEpochSeen)
    else { return nil }
    return repeated
  }

  /// A repeat's id, once `grants` give `model.invoke` for its route with what it proves and its content hash is the
  /// one committed under its signer and unique id; `replayed` for other content.
  private func answer(
    _ repeated: RepeatedModelRequest, under grants: GrantEvaluator, by peer: String
  ) -> Result<UUID, GatewayProblem> {
    let decision = grants.evaluate(
      .modelInvoke, by: peer, attributes: RequestAttributes(route: repeated.route),
      evidence: repeated.evidence, at: now)
    if let refusal = settled(decision) { return .failure(refusal) }
    do {
      let recorded = try ModelRequestRows.row(signer: peer, uniqueID: repeated.uniqueID, in: database)
      try repeated.confirm(againstRecorded: recorded?.contentHash)
    } catch let rejection as ModelRequestRejection {
      return .failure(.modelRequest(rejection))
    } catch {
      return .failure(.modelRequest(.object(.replayStoreUnavailable)))
    }
    return .success(repeated.uniqueID)
  }

  /// Takes a place for a start by `peer`; the refusal when there is none: `over_capacity`, or `session_unavailable`
  /// while the gateway is not serving.
  private func claim(for peer: String) -> GatewayProblem? {
    let (perIdentity, total) = (Int(settings.modelStreamsPerIdentity), Int(settings.modelStreamsTotal))
    let refusal = table.withLock { table -> GatewayProblem? in
      guard table.serving, !table.stopped else { return .sessionUnavailable }
      guard table.count(of: peer) < perIdentity, table.total < total else { return .overCapacity }
      table.claims[peer, default: 0] += 1
      return nil
    }
    return refusal
  }

  private func release(_ peer: String) {
    table.withLock { table in
      table.claims[peer, default: 0] -= 1
      if table.claims[peer] == 0 { table.claims[peer] = nil }
    }
  }

  /// The reservation, the commit with `presence`, the credit of the start's presence signature, then `request`
  /// sent: its id.
  private func begin(
    _ checked: CheckedModelRequest, sending request: ProviderRequest, on route: ModelRoute,
    presence: RecordedPresence?, by peer: String
  ) -> Result<UUID, GatewayProblem> {
    let reservation = Self.reservation(forBodyOf: checked.body.count, on: route)
    let committedAt = now
    let verified: VerifiedModelRequest
    do {
      verified = try ModelRequestRows.commit(
        checked, presence: presence, reservation: reservation, by: verifier, signer: peer,
        in: database, at: committedAt, prunedBefore: committedAt - settings.modelRequestRetentionSeconds,
        budgets: budgets, admit: { startsRefusal(for: peer, spending: true) })
    } catch {
      refused(error, by: peer)
      return .failure(error)
    }
    let key = Key(peer: peer, requestID: verified.object.header.uniqueID)
    logger.info(
      "model_request_started",
      metadata: [
        "peer": "\(peer)", "request_id": "\(Self.text(of: key.requestID))", "route": "\(route.name)",
        "reservation": "\(reservation)", "development": "\(verified.acceptedUnderDevelopmentKey)",
      ])
    send(request, as: key, evidence: AuthorizationEvidence(recorded: presence))
    return .success(key.requestID)
  }

  /// Holds a log for `key` in place of its claim and sends `request` into it, unless the gateway is not serving, then
  /// ending it `shutdown`, or the roster held no longer gives the peer its route with `evidence`, then `grant_ended`,
  /// each unsent. The roster is read before the table's lock, which reads and sweeps take, so a delivery being stored
  /// never holds them up; its task reads it again before it sends, so no adoption is missed: one before that read is
  /// seen there, and one after it ends the request where it finds it held, since the task was made under the lock
  /// that holds it.
  private func send(_ request: ProviderRequest, as key: Key, evidence: AuthorizationEvidence) {
    let log = ModelReplyLog(maximumBytes: Int(settings.modelReplyMaxBytes))
    let (elapsed, time) = (clockGuard.elapsed, now)
    let checked = roster.held.head
    let allowed =
      granted(key.peer, route: request.route.name, evidence: evidence, under: checked, at: time) == .allowed
    interleaving.beforeHold()
    let unsent = table.withLock { table -> ModelRequestEnd? in
      table.claims[key.peer, default: 0] -= 1
      if table.claims[key.peer] == 0 { table.claims[key.peer] = nil }
      guard table.serving, !table.stopped else { return .shutdown }
      guard allowed else { return .grantEnded }
      // Made under the lock, so whatever ends the request finds the task to cancel.
      let task = Task { [upstream, roster] in
        defer { self.interleaving.afterReply() }
        let head = roster.held.head
        if head.contentHash != checked.contentHash { self.endUngranted(under: head) }
        guard log.end == nil, !Task.isCancelled else { return }
        await upstream.send(request, into: log)
        self.recordEnd(of: key, log)
      }
      table.held[key] = Held(
        route: request.route.name, evidence: evidence, log: log, task: task, lastRead: elapsed)
      table.places[key.peer, default: 0] += 1
      return nil
    }
    if let unsent {
      log.end(unsent)
      recordEnd(of: key, log)
    }
  }

  /// The refusal of a start by `peer` past `model_starts_per_minute`, with the whole seconds until it has one, at least
  /// one; nil when it has one, which is spent when `spending`. Without spending, nothing is charged, so a start past
  /// the rate is refused before it takes a place or reaches the database, and one let by is charged as the commit's
  /// last step.
  private func startsRefusal(for peer: String, spending: Bool = false) -> GatewayProblem? {
    let elapsed = clockGuard.elapsed
    let wait = starts.withLock { starts in
      spending ? starts.spend(peer, at: elapsed) : starts.wait(toSpend: peer, at: elapsed)
    }
    guard let wait else { return nil }
    return .startsRateLimited(retryAfterSeconds: GatewayProblem.seconds(toWait: wait))
  }

  /// Counts a start refused for a limit of the gateway's own, over capacity, past its starts a minute or a budget, the
  /// last by the budget it names too, and logs the last two, at most once a minute for each identity and budget, and
  /// for the gateway's own budget once a minute in all, whenever the start does not fit it, named or not, which also
  /// raises its alert once a month.
  private func refused(_ refusal: GatewayProblem, by peer: String) {
    let elapsed = clockGuard.elapsed
    switch refusal {
    case .overCapacity:
      metrics.increment(MetricCatalog.modelRefusalsTotal, labels: [LabelValue(Reason.overCapacity)])
    case .startsRateLimited(let seconds):
      metrics.increment(MetricCatalog.modelRefusalsTotal, labels: [LabelValue(Reason.rateLimited)])
      guard lines.withLock({ $0.admit("starts \(peer)", at: elapsed) }) else { return }
      logger.notice(
        "model_start_rate_limited", metadata: ["peer": "\(peer)", "retry_after_seconds": "\(seconds)"])
    case .quotaExceeded(let budget, let resetsAt, let fleetResetsAt):
      metrics.increment(MetricCatalog.modelRefusalsTotal, labels: [LabelValue(Reason.quotaExceeded)])
      spending.refused(budget, fleetResetsAt: fleetResetsAt)
      func limit(of budget: Budget) -> String {
        GatewaySettings.text(of: budgets.limit(of: budget).map { Int64($0 / 1_000_000) })
      }
      if budget != .fleetMonth, lines.withLock({ $0.admit("\(budget.rawValue) \(peer)", at: elapsed) }) {
        logger.info(
          "model_device_budget_reached",
          metadata: [
            "peer": "\(peer)", "budget": "\(budget.rawValue)", "limit_usd": "\(limit(of: budget))",
            "resets_at": "\(resetsAt)",
          ])
      }
      guard let fleetResetsAt, lines.withLock({ $0.admit(Budget.fleetMonth.rawValue, at: elapsed) }) else {
        return
      }
      logger.warning(
        "model_budget_reached",
        metadata: [
          "budget": "\(Budget.fleetMonth.rawValue)", "limit_usd": "\(limit(of: .fleetMonth))",
          "resets_at": "\(fleetResetsAt)",
        ])
    default: return
    }
  }

  /// The most the request can cost, in millionths of a USD, rounded up: its route's output cap at the dearest output
  /// price, and its provider request's bytes, halved and rounded up, as tokens at the dearest input price, of the
  /// route's prices and every fallback model's. An input price is the dearest of `input`, `cache_write` and
  /// `cache_read`, since a request may write its whole input to the cache.
  static func reservation(forBodyOf count: Int, on route: ModelRoute) -> UInt64 {
    let priced = [route.prices] + route.fallbackPrices.values
    let input = UInt64(priced.map { max($0.input, $0.cacheWrite, $0.cacheRead) }.max() ?? 0)
    let output = UInt64(priced.map(\.output).max() ?? 0)
    let tokens = UInt64(count / 2 + count % 2)
    return (tokens * input + UInt64(route.maxTokens) * output + 999_999) / 1_000_000
  }

  // MARK: Read and cancel

  /// What the reply of `peer`'s request `id` holds from `offset`, at most ``readMaximum`` bytes: given once bytes are
  /// there, but no sooner than ``readSpacing`` after the last answer to a read of it, and after `wait` seconds when
  /// none came. A request whose log is let go answers its end and its length alone, with no bytes and no head.
  func read(
    _ id: String, from offset: Int64, waiting wait: Int64, by peer: String
  ) async -> Result<ModelReplyRead, GatewayProblem> {
    guard (0...Self.longestWait).contains(wait) else {
      return .failure(.invalidQuery(detail: "wait must be from 0 to \(Self.longestWait)"))
    }
    guard let offset = Int(exactly: offset), offset >= 0 else {
      return .failure(.invalidQuery(detail: "offset past the reply"))
    }
    let found: Found
    switch find(id, by: peer) {
    case .failure(let refusal): return .failure(refusal)
    case .success(let request): found = request
    }
    switch found {
    case .recorded(let row, let unrecorded):
      var (end, length): (ModelRequestEnd?, Int?) = (nil, nil)
      if let unrecorded {
        (end, length) = (unrecorded.end, unrecorded.length)
      } else if row.state != ModelRequestRows.running {
        (end, length) = (ModelRequestEnd(rawValue: row.state), row.length)
      }
      return .success(ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: end, length: length))
    case .held(let key, let log, _):
      guard log.read(from: offset, atMost: 0) != nil else {
        return .failure(.invalidQuery(detail: "offset past the reply"))
      }
      return .success(await waitForReply(of: key, in: log, from: offset, for: .seconds(wait)))
    }
  }

  /// Stops `peer`'s request `id` as `canceled`, unless it ended already, and lets go of its log and its place at
  /// once; answered the same however often it is asked.
  func cancel(_ id: String, by peer: String) -> Result<Void, GatewayProblem> {
    switch find(id, by: peer) {
    case .failure(let refusal): return .failure(refusal)
    case .success(.recorded): return .success(())
    case .success(.held(let key, let log, let task)):
      finish([(key, log, task)], as: .canceled)
      table.withLock { $0.letGo(key) }
      return .success(())
    }
  }

  private enum Found {
    case held(Key, ModelReplyLog, Task<Void, Never>)
    /// Its row, with the end its row could not record, if any.
    case recorded(ModelRequestRow, Ending?)
  }

  /// `peer`'s request `id`, once the roster is within the bound for other work and the peer's grant still covers the
  /// request's route; `not_found` for an id that is not one of the peer's.
  private func find(_ id: String, by peer: String) -> Result<Found, GatewayProblem> {
    let held = roster.held
    guard held.staleness.permits(GatewayRoster.boundingWork, at: now) else { return .failure(.rosterStale) }
    guard let requestID = Self.requestID(id) else { return .failure(.notFound) }
    let key = Key(peer: peer, requestID: requestID)
    let found: Found
    let route: String
    let evidence: AuthorizationEvidence
    if let request = table.withLock({ $0.held[key] }) {
      (found, route, evidence) = (.held(key, request.log, request.task), request.route, request.evidence)
    } else {
      let row: ModelRequestRow?
      do {
        row = try ModelRequestRows.row(signer: peer, uniqueID: requestID, in: database)
      } catch {
        return .failure(.modelRequest(.object(.replayStoreUnavailable)))
      }
      guard let row else { return .failure(.notFound) }
      let unrecorded = row.state == ModelRequestRows.running ? table.withLock { $0.unrecorded[key] } : nil
      (found, route, evidence) = (
        .recorded(row, unrecorded), row.route, AuthorizationEvidence(recorded: row.presence)
      )
    }
    if let refusal = settled(granted(peer, route: route, evidence: evidence, under: held.head, at: now)) {
      return .failure(refusal)
    }
    return .success(found)
  }

  /// Waits as a read does, keeping the request read while it waits. Once it has bytes, the end, or waited `wait`, it
  /// takes its turn (``ReadTurns``), its time taken under the lock as it answers, and reads the log again as it
  /// answers; one that gives up its turn, or whose task is canceled, answers nothing. The read that gives the end frees
  /// the request's place, and keeps its reply for a read again.
  private func waitForReply(
    of key: Key, in log: ModelReplyLog, from offset: Int, for wait: Duration
  ) async -> ModelReplyRead {
    let clock = ContinuousClock()
    let deadline = clock.now + wait
    let started = clockGuard.elapsed
    table.withLock { table in
      table.held[key]?.reading += 1
      table.held[key]?.lastRead = started
    }
    var read = log.read(from: offset, atMost: Self.readMaximum)
    while let pending = read, pending.bytes.isEmpty, pending.end == nil, clock.now < deadline,
      !Task.isCancelled
    {
      try? await clock.sleep(for: Self.pollInterval)
      read = log.read(from: offset, atMost: Self.readMaximum)
    }
    let ticket = table.withLock { $0.held[key]?.turns.join(waitingUntil: deadline) }
    var answered = true
    while let ticket {
      // A log let go has no turns: what is left of it is its end alone.
      let step = table.withLock { $0.held[key]?.turns.step(ticket, at: clock.now) } ?? .answer
      guard case .wait(let until) = step, !Task.isCancelled else {
        answered = step == .answer && !Task.isCancelled
        break
      }
      try? await clock.sleep(until: until)
    }
    if answered { read = log.read(from: offset, atMost: Self.readMaximum) }
    let elapsed = clockGuard.elapsed
    let retained = Int(settings.modelRetainedBytes)
    let evicted = table.withLock { table -> [Eviction] in
      table.held[key]?.reading -= 1
      table.held[key]?.lastRead = elapsed
      if let ticket { table.held[key]?.turns.leave(ticket) }
      guard answered, read?.end != nil, table.held[key]?.holdsPlace == true else { return [] }
      table.freePlace(of: key)
      return table.retain(key, at: elapsed, within: retained)
    }
    report(evicted)
    guard answered, let read else {
      return ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: nil, length: nil)
    }
    return read
  }

  /// Counts and logs each reply let go to keep `model_retained_bytes`.
  private func report(_ evicted: [Eviction]) {
    for eviction in evicted {
      metrics.increment(MetricCatalog.modelRepliesEvictedTotal)
      logger.info(
        "model_reply_evicted",
        metadata: [
          "peer": "\(eviction.key.peer)", "request_id": "\(Self.text(of: eviction.key.requestID))",
          "bytes": "\(eviction.bytes)",
        ])
    }
  }

  // MARK: Ends

  /// Lets go of each log that ended the retention ago or longer, whether or not its end was read and whether or not
  /// a read of it is in flight, abandons each running request no read began for in the abandon time, records again
  /// each end its row could not record, ends each request whose grant has ended, then lets go of journal rows past
  /// their retention and gauges the journal. Run with each sweep.
  func sweep() {
    let elapsed = clockGuard.elapsed
    let retention = Duration.seconds(settings.modelReplyRetentionSeconds)
    let abandon = Duration.seconds(settings.modelReplyAbandonSeconds)
    let (unrecorded, abandoned) = table.withLock {
      table -> ([(Key, Ending)], [(Key, ModelReplyLog, Task<Void, Never>)]) in
      var unrecorded = Array(table.unrecorded)
      var abandoned: [(Key, ModelReplyLog, Task<Void, Never>)] = []
      for (key, held) in table.held {
        if let ended = held.ended {
          if !held.recorded, let ending = Ending(held.log) { unrecorded.append((key, ending)) }
          if elapsed - ended >= retention { table.letGo(key) }
        } else if held.log.end == nil, held.reading == 0, elapsed - held.lastRead >= abandon {
          held.log.end(.abandoned)
          abandoned.append((key, held.log, held.task))
        }
      }
      return (unrecorded, abandoned)
    }
    for (key, ending) in unrecorded { record(ending, of: key, retrying: true) }
    finish(abandoned, as: .abandoned)
    table.withLock { table in
      for (key, _, _) in abandoned { table.letGo(key) }
    }
    endUngranted(under: roster.held.head)
    pruneJournal()
    observeJournal()
  }

  /// Lets go of up to ``ModelUsageRows/pruneBatch`` journal rows of months before the last
  /// `model_usage_retention_months`, the current month, by guarded time, counted among them; never a reserved one.
  private func pruneJournal() {
    let before = UsagePeriod(at: now).earliestMonth(keeping: settings.modelUsageRetentionMonths)
    do {
      let pruned = try ModelUsageRows.prune(before: before, in: database)
      if pruned > 0 {
        spending.pruned(pruned)
        logger.info("model_usage_pruned", metadata: ["count": "\(pruned)", "before": "\(before)"])
      }
    } catch {
      guard lines.withLock({ $0.admit("prune", at: clockGuard.elapsed) }) else { return }
      logger.warning("model_usage_prune_failed")
    }
  }

  /// Gauges the journal's rows and what the gateway's month by guarded time counts against its budget, which may raise
  /// its alert. A journal that cannot be read is logged once a minute at most, and its gauges are left as they were.
  private func observeJournal() {
    let period = UsagePeriod(at: now)
    do {
      let (rows, spent) = try database.withConnection { connection in
        (
          try connection.row("SELECT count(*) FROM model_usage") { try $0.integer(0) } ?? 0,
          try connection.row(ModelUsageRows.fleetSpent, [.text(period.month)]) { try $0.integer(0) } ?? 0
        )
      }
      spending.observe(rows: rows, spent: spent, in: period)
    } catch {
      guard lines.withLock({ $0.admit("observe", at: clockGuard.elapsed) }) else { return }
      logger.warning("model_usage_unread")
    }
  }

  /// Ends, as `grant_ended`, each running request whose peer's grant `roster` no longer gives it for the request's
  /// route. Run as each roster is adopted.
  func endUngranted(under roster: VerifiedRoster) {
    let time = now
    let ended = table.withLock { table in
      table.held.compactMap { key, held -> (Key, ModelReplyLog, Task<Void, Never>)? in
        guard held.log.end == nil,
          granted(key.peer, route: held.route, evidence: held.evidence, under: roster, at: time) != .allowed
        else { return nil }
        return (key, held.log, held.task)
      }
    }
    finish(ended, as: .grantEnded)
  }

  /// Why every request ended `shutdown`, as `model_requests_ended` logs it.
  enum Teardown: String {
    /// A roster the gateway adopted ended its standing.
    case standingEnded = "standing_ended"
    /// The gateway stopped, or a start found requests its last run left running.
    case stopped
  }

  /// Ends every running request as `shutdown`, and starts none until ``resume()``: the gateway left serving, or, for
  /// ``Teardown/stopped``, stops, after which none starts again.
  func endAll(because reason: Teardown) {
    let ended = table.withLock { table in
      switch reason {
      case .standingEnded: table.serving = false
      case .stopped: table.stopped = true
      }
      return table.held.compactMap { key, held -> (Key, ModelReplyLog, Task<Void, Never>)? in
        held.log.end == nil ? (key, held.log, held.task) : nil
      }
    }
    finish(ended, as: .shutdown)
    logger.info(
      "model_requests_ended", metadata: ["reason": "\(reason.rawValue)", "count": "\(ended.count)"])
  }

  /// Starts are taken again: the gateway serves once more.
  func resume() { table.withLock { $0.serving = true } }

  /// Ends each request as `end`, unless it ended already, stops its provider request, and records the end.
  private func finish(_ requests: [(Key, ModelReplyLog, Task<Void, Never>)], as end: ModelRequestEnd) {
    for (key, log, task) in requests {
      log.end(end)
      task.cancel()
      recordEnd(of: key, log)
    }
  }

  /// Records the end `log` holds in its request's row, and logs it; its retention runs from the first time this is
  /// asked. A failure is logged only the first time, as the log keeps, since the provider's task may ask again after
  /// what ended the request let go of it.
  private func recordEnd(of key: Key, _ log: ModelReplyLog) {
    guard let ending = Ending(log) else { return }
    let elapsed = clockGuard.elapsed
    table.withLock { table in
      if table.held[key]?.ended == nil { table.held[key]?.ended = elapsed }
    }
    record(ending, of: key, retrying: log.askToRecord())
  }

  /// Records `ending` in `key`'s row, once, with its settlement, and logs both. One the row cannot record stays to be
  /// recorded again at each sweep, logged `model_request_end_unrecorded` the first time only, and a read of a request
  /// no longer held is given it meanwhile.
  private func record(_ ending: Ending, of key: Key, retrying: Bool) {
    let id = Self.text(of: key.requestID)
    let recorded: ModelRequestRows.RecordedEnd?
    do {
      recorded = try ModelRequestRows.end(
        signer: key.peer, uniqueID: key.requestID, as: ending.end, length: ending.length,
        settlement: ending.settlement, at: now, in: database)
    } catch {
      table.withLock { table in
        if table.held[key] == nil { table.unrecorded[key] = ending }
      }
      if !retrying {
        logger.warning(
          "model_request_end_unrecorded",
          metadata: ["peer": "\(key.peer)", "request_id": "\(id)", "end": "\(ending.end.rawValue)"])
      }
      return
    }
    table.withLock { table in
      table.held[key]?.recorded = true
      table.unrecorded[key] = nil
    }
    guard let recorded else { return }
    logger.info(
      "model_request_ended",
      metadata: [
        "peer": "\(key.peer)", "request_id": "\(id)", "end": "\(ending.end.rawValue)",
        "status": "\(ending.status.map { String($0) } ?? "none")", "bytes": "\(ending.length)",
      ])
    // A request committed before the journal is in none, so it is settled by nothing.
    guard let settled = recorded.settled else { return }
    logger.info(
      "model_request_settled",
      metadata: [
        "peer": "\(key.peer)", "request_id": "\(id)", "basis": "\(ending.settlement.basis.rawValue)",
        "charged": "\(settled.charged)",
      ])
    if let model = ending.settlement.unpriced {
      logger.warning(
        "model_usage_unpriced",
        metadata: [
          "peer": "\(key.peer)", "request_id": "\(id)",
          "model": "\(Token.isValid(model) ? model : "unnamed")",
        ])
    }
    spending.count(ending.settlement, settled)
  }

  // MARK: Grants

  /// Whether `roster` gives `peer` `model.invoke` for `route` now, evaluated with `evidence`, what the request's
  /// start was verified with: a presence signature it carried still counts, but only while `roster` holds the same
  /// presence key for the peer, and only while that key proves a touch.
  private func granted(
    _ peer: String, route: String, evidence: AuthorizationEvidence, under roster: VerifiedRoster,
    at now: Int64
  ) -> AuthorizationDecision {
    GrantEvaluator(roster: roster).evaluate(
      .modelInvoke, by: peer, attributes: RequestAttributes(route: route), evidence: evidence, at: now)
  }

  /// Counts `decision` as the gateway's, and answers its refusal; nil when it allows.
  private func settled(_ decision: AuthorizationDecision) -> GatewayProblem? {
    metrics.countDecision(decision, on: .modelInvoke)
    guard case .denied(let denial) = decision else { return nil }
    return .denied(denial)
  }

  // MARK: Ids

  /// A request id as the API carries it: the object's unique id, lowercase.
  static func text(of id: UUID) -> String { id.uuidString.lowercased() }

  /// The id `text` names, in the form ``text(of:)`` gives; nil for any other.
  static func requestID(_ text: String) -> UUID? {
    guard let id = UUID(uuidString: text), Self.text(of: id) == text else { return nil }
    return id
  }
}

/// The lines logged in the last minute, by what each is of, so a refusal met again and again is logged once a minute
/// at most. Bounded by what is refused in a minute: every identity of the roster, for each budget.
private struct RecentLines {
  static let window: Duration = .seconds(60)
  private var logged: [String: Duration] = [:]

  /// Whether a line of `kind` is logged at `now`, on the elapsed clock: not when one was in the last minute.
  mutating func admit(_ kind: String, at now: Duration) -> Bool {
    logged = logged.filter { now - $0.value < Self.window }
    guard logged[kind] == nil else { return false }
    logged[kind] = now
    return true
  }
}

/// The turns the reads of one request take to answer (docs/spec/gateway.md, "Reading"): the first come first, each
/// answer at least ``ModelRequests/readSpacing`` after the one before. A read waits for its turn until the later of its
/// own wait and the spacing after the answer before it came, so one with no read ahead of it always has its turn; past
/// that it gives up its turn, so no read waits on those ahead of it for longer.
struct ReadTurns: Sendable {
  typealias Instant = ContinuousClock.Instant

  /// What a read does next.
  enum Step: Equatable {
    /// Answers now: its turn came.
    case answer
    /// Answers nothing: its turn did not come in time, and it has left the line.
    case giveUp
    /// Looks again at this time.
    case wait(until: Instant)
  }

  /// When the last answer was given.
  private var lastAnswer: Instant?
  /// The reads waiting for their turn, in the order they came, each with the time it gives up at.
  private var waiting: [(ticket: Int, bound: Instant)] = []
  private var next = 0

  /// A read that comes for its turn, its own wait running until `deadline`: its ticket.
  mutating func join(waitingUntil deadline: Instant) -> Int {
    defer { next += 1 }
    let spaced = lastAnswer.map { $0 + ModelRequests.readSpacing } ?? deadline
    waiting.append((next, max(deadline, spaced)))
    return next
  }

  /// What `ticket`'s read does at `now`: answers, when it is first in line and the spacing has passed since the last
  /// answer; gives up, past the time it gives up at; or waits.
  mutating func step(_ ticket: Int, at now: Instant) -> Step {
    guard let index = waiting.firstIndex(where: { $0.ticket == ticket }) else { return .giveUp }
    let turn = lastAnswer.map { $0 + ModelRequests.readSpacing } ?? now
    if index == 0, now >= turn {
      waiting.removeFirst()
      lastAnswer = now
      return .answer
    }
    let bound = waiting[index].bound
    guard now < bound else {
      waiting.remove(at: index)
      return .giveUp
    }
    return .wait(until: min(bound, index == 0 ? turn : max(turn, now + ModelRequests.pollInterval)))
  }

  /// `ticket`'s read leaves the line, whether or not it had its turn.
  mutating func leave(_ ticket: Int) { waiting.removeAll { $0.ticket == ticket } }
}
