import CerebryteSession
import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Carries the generated client's requests inside the client's session (docs/spec/session.md, "Use"): each request's
/// method, path with its query, content type and body become a ``SessionRequest``, and the ``SessionResponse`` back
/// becomes its response, so every operation is called the same way over any carrier. Other headers are not carried,
/// either way: a response message has none, so a 503's `Retry-After` does not cross the session. The server URL is not
/// used, since the session, not the URL, names the coordinator.
public struct SessionClientTransport: ClientTransport {
  private let client: SessionClient

  public init(client: SessionClient) { self.client = client }

  public func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    let contentType = request.headerFields[.contentType]
    // A request message carries a body only with its content type.
    guard contentType != nil || body == nil else { throw ClientFailure.frame(.invalidMessage) }
    let response = try await client.send(
      SessionRequest(
        method: request.method.rawValue, path: request.path ?? "/", contentType: contentType,
        body: try await Self.bytes(of: body)))
    var fields = HTTPFields()
    if let type = response.contentType { fields[.contentType] = type }
    return (
      HTTPResponse(status: .init(code: response.status), headerFields: fields),
      response.contentType == nil ? nil : HTTPBody(response.body)
    )
  }

  /// The body, read only up to what one frame's plaintext can hold; empty when there is none.
  private static func bytes(of body: HTTPBody?) async throws -> Data {
    guard let body else { return Data() }
    return try await Data(collecting: body, upTo: Frame.maximumPlaintextCount)
  }
}
