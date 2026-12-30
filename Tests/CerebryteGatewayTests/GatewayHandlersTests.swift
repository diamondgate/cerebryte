import CerebryteProtocol
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import CerebryteGateway

/// The table lists exactly the operations generated from the gateway's document: each registers, and each listed
/// has a handler.
@Test(.timeLimit(.minutes(1))) func theRouteTableIsTheGeneratedOperations() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let handlers = GatewayHandlers()
  try GatewayAPI(
    routes: try GatewayScene.routes, roster: gateway.roster, clock: scene.clock, metrics: gateway.metrics,
    requests: gateway.requests, usage: ModelUsage(database: gateway.database, settings: GatewaySettings()),
    reads: UsageReads(perMinute: 6, elapsed: { .zero }, logger: scene.log.logger)
  ).registerHandlers(on: handlers)
  for (route, operation) in GatewayHandlers.routes {
    let path = route.path.replacing("{request_id}", with: "r1")
    #expect(handlers.match(route.method, path)?.operation == operation)
    #expect(handlers.match(route.method, path + "?x=1")?.operation == operation)
  }
  #expect(handlers.match(.get, "/model/routes/") == nil)
  #expect(handlers.match(.post, "/model/routes") == nil)
  #expect(handlers.match(.post, "/model/requests/") == nil)
  #expect(handlers.match(.get, "/model/requests//stream") == nil)
  #expect(handlers.match(.get, "/model/requests/r1/stream/x") == nil)
  #expect(handlers.match(.post, "/model/requests/r1/stream") == nil)
}

/// A path's parameter is the segment it stands at, as it came, query left out.
@Test(.timeLimit(.minutes(1))) func aPathParameterIsTheSegmentItStandsAt() throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let handlers = GatewayHandlers()
  try GatewayAPI(
    routes: try GatewayScene.routes, roster: gateway.roster, clock: scene.clock, metrics: gateway.metrics,
    requests: gateway.requests, usage: ModelUsage(database: gateway.database, settings: GatewaySettings()),
    reads: UsageReads(perMinute: 6, elapsed: { .zero }, logger: scene.log.logger)
  ).registerHandlers(on: handlers)
  let match = try #require(handlers.match(.get, "/model/requests/a%2Fb/stream?offset=0"))
  #expect(match.operation == "readModelStream")
  #expect(match.pathParameters == ["request_id": "a%2Fb"])
  #expect(handlers.match(.get, "/model/routes")?.pathParameters == [:])
}

/// An operation the table does not list cannot be registered.
@Test(.timeLimit(.minutes(1))) func anUnlistedOperationIsNotRegistered() {
  let handlers = GatewayHandlers()
  #expect(throws: UnlistedOperation.self) {
    try handlers.register({ _, _, _ in (HTTPResponse(status: .ok), nil) }, method: .get, path: "/jobs")
  }
  #expect(handlers.match(.get, "/jobs") == nil)
}
