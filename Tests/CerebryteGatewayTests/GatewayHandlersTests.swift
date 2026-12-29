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
    routes: try GatewayScene.routes, roster: gateway.roster, clock: scene.clock, metrics: gateway.metrics
  ).registerHandlers(on: handlers)
  for (route, operation) in GatewayHandlers.routes {
    #expect(handlers.match(route.method, route.path)?.operation == operation)
    #expect(handlers.match(route.method, route.path + "?x=1")?.operation == operation)
  }
  #expect(handlers.match(.get, "/model/routes/") == nil)
  #expect(handlers.match(.post, "/model/routes") == nil)
}

/// An operation the table does not list cannot be registered.
@Test(.timeLimit(.minutes(1))) func anUnlistedOperationIsNotRegistered() {
  let handlers = GatewayHandlers()
  #expect(throws: UnlistedOperation.self) {
    try handlers.register({ _, _, _ in (HTTPResponse(status: .ok), nil) }, method: .get, path: "/jobs")
  }
  #expect(handlers.match(.get, "/jobs") == nil)
}
