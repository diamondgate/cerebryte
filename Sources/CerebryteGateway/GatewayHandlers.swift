import HTTPTypes
import OpenAPIRuntime
import Synchronization

/// The gateway's generated handlers, recorded by method and path as the generated code registers them, to answer a
/// session's requests through (docs/spec/gateway.md, "Operations"). The gateway has no listener: nothing is
/// registered with an HTTP router, and every request reaches a handler inside a session.
final class GatewayHandlers: ServerTransport, Sendable {
  typealias Handler =
    @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)

  /// An operation's method and path.
  struct Route: Hashable, Sendable {
    let method: HTTPRequest.Method
    let path: String
  }

  /// A request's operation, by its id, and its handler.
  struct Match: Sendable {
    let operation: String
    let handler: Handler
  }

  /// Every operation of the gateway's API, by its id, by method and path. A test holds it equal to the operations
  /// generated from the gateway's document, and an operation it does not list cannot be registered, so none is
  /// answered without a rule. Each is asked only inside a session, from any origin (the document's guard test holds
  /// that). None has a path parameter yet, so a path matches its operation exactly.
  static let routes: [Route: String] = [Route(method: .get, path: "/model/routes"): "listModelRoutes"]

  private let recorded = Mutex<[Route: Handler]>([:])

  func register(
    _ handler:
      @Sendable @escaping (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (
        HTTPResponse, HTTPBody?
      ),
    method: HTTPRequest.Method, path: String
  ) throws {
    let route = Route(method: method, path: path)
    guard Self.routes[route] != nil else { throw UnlistedOperation(route: route) }
    recorded.withLock { $0[route] = handler }
  }

  /// The operation `method` and `path`, without its query, name; nil when no operation is registered there.
  func match(_ method: HTTPRequest.Method, _ path: String) -> Match? {
    let route = Route(method: method, path: String(path.prefix { $0 != "?" }))
    guard let operation = Self.routes[route], let handler = recorded.withLock({ $0[route] }) else {
      return nil
    }
    return Match(operation: operation, handler: handler)
  }
}

/// An operation registered that ``GatewayHandlers/routes`` does not list: a build defect, refused at start.
struct UnlistedOperation: Error, CustomStringConvertible {
  let route: GatewayHandlers.Route

  var description: String { "\(route.method) \(route.path) has no rule" }
}
