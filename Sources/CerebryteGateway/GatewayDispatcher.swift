import CerebryteSession
import CerebryteSessionServer
import Foundation
import HTTPTypes
import Logging
import OpenAPIRuntime

/// Who a request the gateway answers is from: its session's peer, for as long as the request's handler runs. There is
/// none outside a session, and the gateway answers nothing outside one.
enum GatewayPrincipal {
  @TaskLocal static var current: String?
}

/// Answers a session's request through the recorded handler of the operation it names, with the session's peer as the
/// request's principal, and logs each, a start and a cancel among them, as `session_read`. The handler makes every
/// check of its operation. Unlike the coordinator's dispatcher, nothing here is withdrawn when a connection closes: a
/// model request is not ended by its session's end.
struct GatewayDispatcher: Sendable {
  let handlers: GatewayHandlers
  let logger: Logger

  func answer(_ request: SessionRequest, in exchange: SessionExchange) async -> SessionResponse {
    guard let method = HTTPRequest.Method(request.method), let match = handlers.match(method, request.path)
    else {
      return GatewayProblem.notFound.sessionResponse
    }
    let response = await answer(request, method: method, to: match, in: exchange)
    var metadata: Logger.Metadata = [
      "session_id": "\(exchange.sessionID)", "peer": "\(exchange.peer)", "operation": "\(match.operation)",
      "status": "\(response.status)",
    ]
    if let reason = response.reason { metadata["reason"] = "\(reason)" }
    logger.info("session_read", metadata: metadata)
    return response
  }

  private func answer(
    _ request: SessionRequest, method: HTTPRequest.Method, to match: GatewayHandlers.Match,
    in exchange: SessionExchange
  ) async -> SessionResponse {
    var fields = HTTPFields()
    if let contentType = request.contentType { fields[.contentType] = contentType }
    let http = HTTPRequest(
      method: method, scheme: nil, authority: nil, path: request.path, headerFields: fields)
    let body = request.contentType.map { _ in HTTPBody(request.body) }
    do {
      return try await GatewayPrincipal.$current.withValue(exchange.peer) {
        let (response, responseBody) = try await match.handler(
          http, body, ServerRequestMetadata(pathParameters: match.pathParameters))
        guard let bytes = try await Self.collect(responseBody) else {
          return GatewayProblem.responseTooLarge.sessionResponse
        }
        return SessionResponse(
          status: response.status.code, contentType: response.headerFields[.contentType], body: bytes)
      }
    } catch {
      return GatewayProblem.internalError.sessionResponse
    }
  }

  /// The bytes of `body`; nil once they pass what a frame can carry.
  private static func collect(_ body: HTTPBody?) async throws -> Data? {
    var bytes = Data()
    guard let body else { return bytes }
    for try await chunk in body {
      guard bytes.count + chunk.count <= Frame.maximumPlaintextCount else { return nil }
      bytes.append(contentsOf: chunk)
    }
    return bytes
  }
}

extension SessionResponse {
  /// The problem's reason, when the response is one.
  fileprivate var reason: String? {
    guard !(200..<300).contains(status) else { return nil }
    return (try? JSONDecoder().decode(ProblemReason.self, from: body))?.reason
  }
}

private struct ProblemReason: Decodable {
  let reason: String
}
