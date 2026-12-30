import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import Foundation
import OpenAPIRuntime

/// The gateway's API (`Sources/CerebryteGatewayAPI/openapi.yaml`), answered for the session's peer
/// (``GatewayPrincipal``) under the roster the gateway holds, at guarded time.
struct GatewayAPI: APIProtocol {
  let routes: ModelRoutes
  let roster: GatewayRoster
  let clock: any VerifyingClock
  let metrics: MetricRegistry
  let requests: ModelRequests
  let usage: ModelUsage
  let reads: UsageReads

  /// The routes the peer's `model.invoke` grants cover, in the routes file's order, each evaluated with its name as
  /// the request's route. 403 with the evaluator's reason, `permission_not_granted` for no binding at all, when the
  /// peer holds no live grant of it whose condition a session meets, whatever the route: checked once, with no route
  /// and no evidence, so a grant that needs presence is `presence_required`. An empty list when it holds
  /// one that covers none of the routes. 503 `roster_stale` past the roster's bound. Each decision that settles the
  /// answer is counted: a refusal, and each route's.
  func listModelRoutes(
    _ input: Operations.listModelRoutes.Input
  ) async throws -> Operations.listModelRoutes.Output {
    guard let peer = GatewayPrincipal.current else {
      return .default(statusCode: GatewayProblem.internalError.status, GatewayProblem.internalError.response)
    }
    guard roster.isFresh(on: clock) else { return .serviceUnavailable(GatewayProblem.rosterStale.response) }
    let now = wholeSeconds(clock.now())
    let grants = GrantEvaluator(roster: roster.held.head)
    if case .denied(let denial) = grants.holds(.modelInvoke, by: peer, evidence: .none, at: now) {
      metrics.countDecision(.denied(denial), on: .modelInvoke)
      return .forbidden(GatewayProblem.denied(denial).response)
    }
    let allowed = routes.routes.filter { route in
      let decision = grants.evaluate(
        .modelInvoke, by: peer, attributes: RequestAttributes(route: route.name), evidence: .none, at: now)
      metrics.countDecision(decision, on: .modelInvoke)
      return decision == .allowed
    }
    let listed = allowed.map(Self.listing)
    return .ok(.init(body: .json(Components.Schemas.ModelRoutes(routes: listed))))
  }

  /// A route as the listing gives it: all a client needs to build a request the route takes.
  static func listing(_ route: ModelRoute) -> Components.Schemas.ModelRoute {
    Components.Schemas.ModelRoute(
      name: route.name, dialect: route.dialect.rawValue, model: route.model, max_tokens: route.maxTokens,
      prices: listing(route.prices), versions: route.versions, betas: route.betas, efforts: route.efforts,
      fallbacks: route.fallbacks,
      fallback_prices: route.fallbacks
        ? .init(additionalProperties: route.fallbackPrices.mapValues(listing)) : nil)
  }

  private static func listing(_ prices: ModelPrices) -> Components.Schemas.ModelPrices {
    Components.Schemas.ModelPrices(
      input: prices.input, output: prices.output, cache_write: prices.cacheWrite, cache_read: prices.cacheRead
    )
  }

  /// Starts the request the start body carries (``ModelRequests/start(_:version:betas:by:)``): 202 with its id.
  func startModelRequest(
    _ input: Operations.startModelRequest.Input
  ) async throws -> Operations.startModelRequest.Output {
    guard let peer = GatewayPrincipal.current else { return .refused(.internalError) }
    guard case .application_vnd_period_cerebryte_period_model_hyphen_start(let body) = input.body else {
      return .refused(.internalError)
    }
    let start: Data
    do {
      start = try await Data(collecting: body, upTo: ModelRequestObject.maximumStartSize)
    } catch {
      return .refused(.modelRequest(.bodyTooLarge))
    }
    switch requests.start(start, version: input.query.version, betas: input.query.beta ?? [], by: peer) {
    case .success(let id):
      return .accepted(.init(body: .json(.init(request_id: ModelRequests.text(of: id)))))
    case .failure(let refusal):
      return .refused(refusal)
    }
  }

  /// The next bytes of a request's reply (``ModelRequests/read(_:from:waiting:by:)``).
  func readModelStream(
    _ input: Operations.readModelStream.Input
  ) async throws -> Operations.readModelStream.Output {
    guard let peer = GatewayPrincipal.current else { return .refused(.internalError) }
    let read = await requests.read(
      input.path.request_id, from: input.query.offset, waiting: input.query.wait ?? 0, by: peer)
    switch read {
    case .success(let read):
      return .ok(.init(body: .json(Self.stream(read))))
    case .failure(let refusal):
      return .refused(refusal)
    }
  }

  /// Stops a request (``ModelRequests/cancel(_:by:)``): 204, however often it is sent.
  func cancelModelRequest(
    _ input: Operations.cancelModelRequest.Input
  ) async throws -> Operations.cancelModelRequest.Output {
    guard let peer = GatewayPrincipal.current else { return .refused(.internalError) }
    switch requests.cancel(input.path.request_id, by: peer) {
    case .success: return .noContent(.init())
    case .failure(let refusal): return .refused(refusal)
    }
  }

  /// The usage journal's totals for the query (``ModelUsage/report(_:at:)``), at guarded time. First whether the peer
  /// holds a live `model.usage.read` grant whose condition a session meets, whatever its scope, with no evidence, as
  /// the listing asks of `model.invoke`: 403 with the evaluator's reason when it does not. Then the query, 400
  /// `invalid_query` when it breaks a rule; then the grant evaluated for it, its own identity's requests being the
  /// peer's alone, so a grant scoped `own` reads no other identity's and never the fleet's: 403 `out_of_scope`. Then
  /// one of the peer's reads a minute, spent, 429 `rate_limited` past `model_usage_reads_per_minute`. 503
  /// `roster_stale` past the roster's bound for other work, and `store_unavailable` when the journal cannot be read.
  /// Each decision that settles the answer is counted under `model.usage.read`, and each read once in
  /// `model_usage_reads_total`, under its result.
  func getModelUsage(_ input: Operations.getModelUsage.Input) async throws -> Operations.getModelUsage.Output
  {
    guard let peer = GatewayPrincipal.current else { return .refused(.internalError) }
    let (result, answer) = read(input.query, by: peer)
    metrics.increment(MetricCatalog.modelUsageReadsTotal, labels: [LabelValue(result)])
    return answer
  }

  /// The answer to `peer`'s usage read of `asked` (``getModelUsage(_:)``), with its result.
  private func read(
    _ asked: Operations.getModelUsage.Input.Query, by peer: String
  ) -> (UsageReadResult, Operations.getModelUsage.Output) {
    guard roster.isFresh(on: clock) else { return (.rosterStale, .refused(.rosterStale)) }
    let now = wholeSeconds(clock.now())
    let grants = GrantEvaluator(roster: roster.held.head)
    if case .denied(let denial) = grants.holds(.modelUsageRead, by: peer, evidence: .none, at: now) {
      metrics.countDecision(.denied(denial), on: .modelUsageRead)
      return (.denied, .refused(.denied(denial)))
    }
    let query: UsageQuery
    do {
      query = try UsageQuery(
        scope: asked.scope, identity: asked.identity, from: asked.from, to: asked.to, peer: peer, at: now)
    } catch {
      return (.invalid, .refused(error))
    }
    let decision = grants.evaluate(
      .modelUsageRead, by: peer, attributes: RequestAttributes(own: query.isOwn(by: peer)), evidence: .none,
      at: now)
    metrics.countDecision(decision, on: .modelUsageRead)
    if case .denied(let denial) = decision { return (.denied, .refused(.denied(denial))) }
    if let refusal = reads.spend(by: peer) { return (.rateLimited, .refused(refusal)) }
    let report: UsageReport
    do {
      report = try usage.report(query, at: now)
    } catch {
      return (.unavailable, .refused(.storeUnavailable))
    }
    return (.served, .ok(.init(body: .json(Self.usage(report)))))
  }

  /// A report as the API gives it: a budget's limit left out when it is unlimited.
  static func usage(_ report: UsageReport) -> Components.Schemas.ModelUsage {
    func totals(_ period: UsageReport.Period) -> (Int64, Int64, Int64) {
      (period.totals.requests, period.totals.charged, period.totals.running)
    }
    return Components.Schemas.ModelUsage(
      retained_from: report.retainedFrom,
      days: report.days.map {
        let (requests, charged, running) = totals($0)
        return .init(day: $0.name, requests: requests, charged: charged, running: running)
      },
      months: report.months.map {
        let (requests, charged, running) = totals($0)
        return .init(month: $0.name, requests: requests, charged: charged, running: running)
      },
      budgets: report.budgets.map {
        .init(
          budget: $0.budget.rawValue, limit: $0.limit.flatMap { Int64(exactly: $0) }, charged: $0.charged,
          resets_at: $0.resetsAt)
      })
  }

  /// A read as the API gives it: the bytes as base64, the head once known, the end with the last byte, with the
  /// reply's length once known.
  static func stream(_ read: ModelReplyRead) -> Components.Schemas.ModelStream {
    Components.Schemas.ModelStream(
      offset: Int64(read.offset), bytes: Base64EncodedData(read.bytes),
      upstream: read.upstream.map {
        Components.Schemas.UpstreamHead(
          status: Int64($0.status), headers: .init(additionalProperties: $0.headers))
      },
      end: read.end.map {
        Components.Schemas.ModelRequestEnd(state: $0.rawValue, length: read.length.map { Int64($0) })
      })
  }
}

extension Operations.startModelRequest.Output {
  fileprivate static func refused(_ refusal: GatewayProblem) -> Self {
    .default(statusCode: refusal.status, refusal.response)
  }
}

extension Operations.readModelStream.Output {
  fileprivate static func refused(_ refusal: GatewayProblem) -> Self {
    .default(statusCode: refusal.status, refusal.response)
  }
}

extension Operations.cancelModelRequest.Output {
  fileprivate static func refused(_ refusal: GatewayProblem) -> Self {
    .default(statusCode: refusal.status, refusal.response)
  }
}

extension Operations.getModelUsage.Output {
  fileprivate static func refused(_ refusal: GatewayProblem) -> Self {
    .default(statusCode: refusal.status, refusal.response)
  }
}

extension MetricRegistry {
  /// Counts a decision on `permission` as the gateway's.
  func countDecision(_ decision: AuthorizationDecision, on permission: PermissionLabel) {
    let (result, reason): (DecisionResult, Reason) =
      switch decision {
      case .allowed: (.allowed, .none)
      case .denied(let denial): (.denied, Reason(token: denial.rawValue))
      }
    increment(
      MetricCatalog.authzDecisionsTotal,
      labels: [
        LabelValue(VerifierLabel.gateway), LabelValue(permission), LabelValue(result),
        LabelValue(reason),
      ])
  }
}
