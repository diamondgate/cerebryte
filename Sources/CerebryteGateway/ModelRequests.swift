import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// The model requests the gateway runs (docs/spec/gateway.md, "Model requests"): each start checked in the spec's
/// order and committed with its replay record, its reply streamed from the provider into a log of its own, read by
/// offset, canceled, abandoned when no one reads it, and ended when the peer's grant or the gateway's standing ends.
/// Every log counts against the capacity of its peer and of the gateway until it is let go: once the retention has
/// passed since it ended, read or not, or once no one read it for the abandon time before a read gave its end.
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
  /// How often a waiting read looks at the log again.
  private static let pollInterval: Duration = .milliseconds(10)

  /// A request by its peer and its object's unique id.
  struct Key: Hashable, Sendable {
    let peer: String
    let requestID: UUID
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
    /// Whether a read has given its end.
    var endRead = false
    /// On the elapsed clock: when its log ended.
    var ended: Duration?
    /// When the last answer to a read of it was given: each answer takes its time under the lock as it is given, at
    /// least ``ModelRequests/readSpacing`` after the one before.
    var lastAnswer: ContinuousClock.Instant?
  }

  private struct Table {
    var held: [Key: Held] = [:]
    /// Starts each peer has under way, counted against capacity until they are held or refused.
    var claims: [String: Int] = [:]
    /// False while the gateway is not serving.
    var serving = true
    /// True once the gateway stops: nothing starts again.
    var stopped = false

    func count(of peer: String) -> Int { held.keys.count { $0.peer == peer } + claims[peer, default: 0] }
    var total: Int { held.count + claims.values.reduce(0, +) }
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
  private let table = Mutex(Table())

  /// Ends every request its last run left running as `shutdown`: its log went with that run. A gateway starts only
  /// serving (``GatewayStartup``), so starts are taken from the first.
  init(
    gatewayID: String, routes: ModelRoutes, roster: GatewayRoster, clockGuard: ClockGuard, database: Database,
    upstream: UpstreamClient, settings: GatewaySettings, metrics: MetricRegistry, logger: Logger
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
    let ended = try ModelRequestRows.endRunning(as: .shutdown, at: now, in: database)
    if ended > 0 {
      logger.info(
        "model_requests_ended", metadata: ["reason": "\(Teardown.stopped.rawValue)", "count": "\(ended)"])
    }
  }

  private var now: Int64 { wholeSeconds(clockGuard.clock.now()) }

  // MARK: Start

  /// Starts the request the start body `start` carries for `peer`, naming `version` and `betas`, and answers its id;
  /// a repeat of one committed is answered the same id, and never started again. In this order: the roster within the
  /// bound for secret-bearing work; the request's verification; `model.invoke` for its route, with what its object
  /// proves; the answer to a repeat; capacity; the provider request on its route; then the reservation against
  /// `max_cost`, with the replay record and the row, in one transaction. A refusal records nothing.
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
      let decision = grants.evaluate(
        .modelInvoke, by: peer, attributes: RequestAttributes(route: repeated.route),
        evidence: repeated.evidence, at: now)
      if let refusal = settled(decision) { return .failure(refusal) }
      return answer(repeated, by: peer)
    case .new(let checked):
      let decision = grants.evaluate(
        .modelInvoke, by: peer, attributes: RequestAttributes(route: checked.route),
        evidence: checked.evidence,
        at: now)
      if let refusal = settled(decision) { return .failure(refusal) }
      if let refusal = claim(for: peer) { return .failure(refusal) }
      let presence = grants.recording(checked.evidence, by: peer)
      let started = begin(checked, presence: presence, by: peer, version: version, betas: betas)
      if case .failure = started { release(peer) }
      return started
    }
  }

  /// A repeat's id, once its content hash is the one committed under its signer and unique id; `replayed` otherwise.
  private func answer(_ repeated: RepeatedModelRequest, by peer: String) -> Result<UUID, GatewayProblem> {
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

  /// Takes a place for a start by `peer`; the refusal when there is none: `over_capacity`, counted, or
  /// `session_unavailable` while the gateway is not serving.
  private func claim(for peer: String) -> GatewayProblem? {
    let (perIdentity, total) = (Int(settings.modelStreamsPerIdentity), Int(settings.modelStreamsTotal))
    let refusal = table.withLock { table -> GatewayProblem? in
      guard table.serving, !table.stopped else { return .sessionUnavailable }
      guard table.count(of: peer) < perIdentity, table.total < total else { return .overCapacity }
      table.claims[peer, default: 0] += 1
      return nil
    }
    if refusal == .overCapacity {
      metrics.increment(MetricCatalog.modelRefusalsTotal, labels: [LabelValue(Reason.overCapacity)])
    }
    return refusal
  }

  private func release(_ peer: String) {
    table.withLock { table in
      table.claims[peer, default: 0] -= 1
      if table.claims[peer] == 0 { table.claims[peer] = nil }
    }
  }

  /// The provider request on its route, the reservation, the commit with `presence`, the credit of the start's
  /// presence signature, then the request sent: its id.
  private func begin(
    _ checked: CheckedModelRequest, presence: RecordedPresence?, by peer: String, version: String,
    betas: [String]
  ) -> Result<UUID, GatewayProblem> {
    guard let route = routes.routes.first(where: { $0.name == checked.route }) else {
      return .failure(.invalidBody(detail: "unknown_route"))
    }
    let request: ProviderRequest
    do {
      request = try ProviderRequest.checking(checked.body, on: route, version: version, betas: betas)
    } catch {
      return .failure(.invalidBody(detail: error.detail))
    }
    let reservation = Self.reservation(forBodyOf: checked.body.count, on: route)
    let committedAt = now
    let verified: VerifiedModelRequest
    do {
      verified = try ModelRequestRows.commit(
        checked, presence: presence, reservation: reservation, by: verifier, signer: peer,
        in: database, at: committedAt, prunedBefore: committedAt - settings.modelRequestRetentionSeconds)
    } catch {
      return .failure(.modelRequest(error))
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

  /// Holds a log for `key` in place of its claim and sends `request` into it; while the gateway is not serving, ends
  /// it `shutdown` instead, unsent.
  private func send(_ request: ProviderRequest, as key: Key, evidence: AuthorizationEvidence) {
    let log = ModelReplyLog(maximumBytes: Int(settings.modelReplyMaxBytes))
    let elapsed = clockGuard.elapsed
    let held = table.withLock { table -> Bool in
      table.claims[key.peer, default: 0] -= 1
      if table.claims[key.peer] == 0 { table.claims[key.peer] = nil }
      guard table.serving, !table.stopped else { return false }
      // Made under the lock, so whatever ends the request finds the task to cancel.
      let task = Task { [upstream] in
        await upstream.send(request, into: log)
        self.recordEnd(of: key, log)
      }
      table.held[key] = Held(
        route: request.route.name, evidence: evidence, log: log, task: task, lastRead: elapsed)
      return true
    }
    if !held {
      log.end(.shutdown)
      recordEnd(of: key, log)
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
  /// none came. A request whose log is let go answers its end alone, with no bytes and no head.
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
    case .recorded(let row):
      let end = row.state == ModelRequestRows.running ? nil : ModelRequestEnd(rawValue: row.state)
      return .success(ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: end))
    case .held(let key, let log, _):
      guard log.read(from: offset, atMost: 0) != nil else {
        return .failure(.invalidQuery(detail: "offset past the reply"))
      }
      return .success(await waitForReply(of: key, in: log, from: offset, for: .seconds(wait)))
    }
  }

  /// Stops `peer`'s request `id` as `canceled`, unless it ended already; answered the same however often it is asked.
  func cancel(_ id: String, by peer: String) -> Result<Void, GatewayProblem> {
    switch find(id, by: peer) {
    case .failure(let refusal): return .failure(refusal)
    case .success(.recorded): return .success(())
    case .success(.held(let key, let log, let task)):
      finish([(key, log, task)], as: .canceled)
      return .success(())
    }
  }

  private enum Found {
    case held(Key, ModelReplyLog, Task<Void, Never>)
    case recorded(ModelRequestRow)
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
      (found, route, evidence) = (
        .recorded(row), row.route, AuthorizationEvidence(recorded: row.presence)
      )
    }
    if let refusal = settled(granted(peer, route: route, evidence: evidence, under: held.head, at: now)) {
      return .failure(refusal)
    }
    return .success(found)
  }

  /// Waits as a read does, keeping the request read while it waits. Once it has bytes, the end, or waited `wait`, it
  /// answers no sooner than ``readSpacing`` after the last answer, taking its own answer's time under the lock as it
  /// answers, so reads that answer together take turns; each reads the log again after waiting its turn.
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
    while !Task.isCancelled,
      let turn = table.withLock({ table -> ContinuousClock.Instant? in
        let now = clock.now
        if let last = table.held[key]?.lastAnswer, now < last + Self.readSpacing {
          return last + Self.readSpacing
        }
        table.held[key]?.lastAnswer = now
        return nil
      })
    {
      try? await clock.sleep(until: turn)
      read = log.read(from: offset, atMost: Self.readMaximum)
    }
    let elapsed = clockGuard.elapsed
    table.withLock { table in
      table.held[key]?.reading -= 1
      table.held[key]?.lastRead = elapsed
      if read?.end != nil { table.held[key]?.endRead = true }
    }
    // A log only grows, so an offset it held once it holds still.
    return read ?? ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: nil)
  }

  // MARK: Ends

  /// Lets go of each log that ended longer ago than the retention, whether or not its end was read, and abandons each
  /// no one has read for the abandon time before a read gave its end, then ends each request whose grant has ended.
  /// Run with each sweep.
  func sweep() {
    let elapsed = clockGuard.elapsed
    let retention = Duration.seconds(settings.modelReplyRetentionSeconds)
    let abandon = Duration.seconds(settings.modelReplyAbandonSeconds)
    let abandoned = table.withLock { table -> [(Key, ModelReplyLog, Task<Void, Never>)] in
      var abandoned: [(Key, ModelReplyLog, Task<Void, Never>)] = []
      for (key, held) in table.held where held.reading == 0 {
        if let ended = held.ended, elapsed - ended >= retention {
          table.held[key] = nil
        } else if !held.endRead, elapsed - held.lastRead >= abandon {
          table.held[key] = nil
          abandoned.append((key, held.log, held.task))
        }
      }
      return abandoned
    }
    finish(abandoned, as: .abandoned)
    endUngranted(under: roster.held.head)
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

  /// Records the end `log` holds in its request's row, once, and logs it; its retention runs from now.
  private func recordEnd(of key: Key, _ log: ModelReplyLog) {
    let reply = log.snapshot
    guard let end = reply.end else { return }
    let elapsed = clockGuard.elapsed
    table.withLock { table in
      if table.held[key]?.ended == nil { table.held[key]?.ended = elapsed }
    }
    let id = Self.text(of: key.requestID)
    do {
      guard
        try ModelRequestRows.end(signer: key.peer, uniqueID: key.requestID, as: end, at: now, in: database)
      else { return }
    } catch {
      logger.warning(
        "model_request_end_unrecorded",
        metadata: ["peer": "\(key.peer)", "request_id": "\(id)", "end": "\(end)"])
      return
    }
    logger.info(
      "model_request_ended",
      metadata: [
        "peer": "\(key.peer)", "request_id": "\(id)", "end": "\(end.rawValue)",
        "status": "\(reply.upstream.map { String($0.status) } ?? "none")", "bytes": "\(reply.bytes.count)",
      ])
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
    metrics.countDecision(decision)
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
