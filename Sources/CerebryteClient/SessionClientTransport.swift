import CerebryteSession
import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Carries the generated client's requests inside the client's session (docs/spec/session.md, "Use"): each request's
/// method, path with its query, content type and body become a ``SessionRequest``, and the ``SessionResponse`` back
/// becomes its response, so every operation is called the same way over any carrier. Other headers are not carried;
/// the server URL is not used, since the session, not the URL, names the coordinator.
public struct SessionClientTransport: ClientTransport {
  private let client: SessionClient

  public init(client: SessionClient) { self.client = client }

  public func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    let contentType = request.headerFields[.contentType]
    let response = try await client.send(
      SessionRequest(
        method: request.method.rawValue, path: request.path ?? "/", contentType: contentType,
        body: try await Self.bytes(of: contentType == nil ? nil : body)))
    var fields = HTTPFields()
    if let type = response.contentType { fields[.contentType] = type }
    return (
      HTTPResponse(status: .init(code: response.status), headerFields: fields),
      response.contentType == nil ? nil : HTTPBody(response.body)
    )
  }

  /// The body, at most what one frame can carry; empty when there is none.
  private static func bytes(of body: HTTPBody?) async throws -> Data {
    guard let body else { return Data() }
    return try await Data(collecting: body, upTo: Frame.maximumCount)
  }
}
