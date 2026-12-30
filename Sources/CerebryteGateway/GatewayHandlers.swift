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

  /// A request's operation, by its id, its handler, and the values its path gives its path's parameters.
  struct Match: Sendable {
    let operation: String
    let handler: Handler
    let pathParameters: [String: Substring]
  }

  /// Every operation of the gateway's API, by its id, by method and path. A test holds it equal to the operations
  /// generated from the gateway's document, and an operation it does not list cannot be registered, so none is
  /// answered without a rule. Each is asked only inside a session, from any origin (the document's guard test holds
  /// that). A path matches an operation segment by segment: a segment `{name}` of the operation's takes any segment
  /// that is not empty as the value of its parameter, and every other must be the same.
  static let routes: [Route: String] = [
    Route(method: .get, path: "/model/routes"): "listModelRoutes",
    Route(method: .post, path: "/model/requests"): "startModelRequest",
    Route(method: .get, path: "/model/requests/{request_id}/stream"): "readModelStream",
    Route(method: .post, path: "/model/requests/{request_id}/cancel"): "cancelModelRequest",
    Route(method: .get, path: "/model/usage"): "getModelUsage",
  ]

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
    let segments = path.prefix { $0 != "?" }.split(separator: "/", omittingEmptySubsequences: false)
    for (route, operation) in Self.routes where route.method == method {
      guard let parameters = Self.parameters(of: segments, in: route.path),
        let handler = recorded.withLock({ $0[route] })
      else { continue }
      return Match(operation: operation, handler: handler, pathParameters: parameters)
    }
    return nil
  }

  /// The values `segments` gives the parameters of `template`; nil when they do not match it.
  private static func parameters(
    of segments: [Substring], in template: String
  ) -> [String: Substring]? {
    let expected = template.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count == expected.count else { return nil }
    var parameters: [String: Substring] = [:]
    for (segment, wanted) in zip(segments, expected) {
      if wanted.hasPrefix("{"), wanted.hasSuffix("}") {
        guard !segment.isEmpty else { return nil }
        parameters[String(wanted.dropFirst().dropLast())] = segment
      } else if segment != wanted {
        return nil
      }
    }
    return parameters
  }
}

/// An operation registered that ``GatewayHandlers/routes`` does not list: a build defect, refused at start.
struct UnlistedOperation: Error, CustomStringConvertible {
  let route: GatewayHandlers.Route

  var description: String { "\(route.method) \(route.path) has no rule" }
}
