import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import Foundation

/// The gateway's API (`Sources/CerebryteGatewayAPI/openapi.yaml`), answered for the session's peer
/// (``GatewayPrincipal``) under the roster the gateway holds, at guarded time.
struct GatewayAPI: APIProtocol {
  let routes: ModelRoutes
  let roster: GatewayRoster
  let clock: any VerifyingClock
  let metrics: MetricRegistry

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
      count(.denied(denial))
      return .forbidden(GatewayProblem.denied(denial).response)
    }
    let allowed = routes.routes.filter { route in
      let decision = grants.evaluate(
        .modelInvoke, by: peer, attributes: RequestAttributes(route: route.name), evidence: .none, at: now)
      count(decision)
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

  /// Counts a decision on `model.invoke` as the gateway's.
  private func count(_ decision: AuthorizationDecision) {
    let (result, reason): (DecisionResult, Reason) =
      switch decision {
      case .allowed: (.allowed, .none)
      case .denied(let denial): (.denied, Reason(token: denial.rawValue))
      }
    metrics.increment(
      MetricCatalog.authzDecisionsTotal,
      labels: [
        LabelValue(VerifierLabel.gateway), LabelValue(PermissionLabel.modelInvoke), LabelValue(result),
        LabelValue(reason),
      ])
  }
}
