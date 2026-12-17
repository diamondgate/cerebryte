import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Carries the generated API client's requests over `URLSession`. The session keeps nothing between requests
/// (no cookies, cache or credentials), goes through no proxy, never follows a redirect, which could lead off the
/// worker's host, and reads no reply larger than any the API sends.
final class URLSessionClientTransport: ClientTransport {
  /// The largest request body the worker sends is a heartbeat, well under the coordinator's 64 KiB limit.
  static let requestBodyLimit = 64 * 1024
  /// Above the largest reply: a heartbeat reply carries at most 1 MiB of rosters, base64-encoded in JSON.
  static let responseBodyLimit = 4 * 1024 * 1024
  /// Longer than the longest claim wait the worker asks for, so a long poll is never cut short.
  static let requestTimeout: TimeInterval = 60
  static let resourceTimeout: TimeInterval = 120

  private let session: URLSession

  /// - Parameter configuration: the base configuration, hardened before use.
  init(configuration: URLSessionConfiguration = .ephemeral) {
    session = URLSession(
      configuration: Self.hardened(configuration), delegate: RedirectRefusal(), delegateQueue: nil)
  }

  deinit { session.finishTasksAndInvalidate() }

  static func hardened(_ base: URLSessionConfiguration) -> URLSessionConfiguration {
    // A copy, so the caller's configuration is left as it was.
    guard let configuration = base.copy() as? URLSessionConfiguration else { return .ephemeral }
    configuration.connectionProxyDictionary = [:]
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.urlCredentialStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.waitsForConnectivity = false
    configuration.timeoutIntervalForRequest = requestTimeout
    configuration.timeoutIntervalForResource = resourceTimeout
    return configuration
  }

  func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    var urlRequest = URLRequest(url: try Self.url(of: request, on: baseURL))
    urlRequest.httpMethod = request.method.rawValue
    for field in request.headerFields {
      urlRequest.addValue(field.value, forHTTPHeaderField: field.name.canonicalName)
    }
    if let body {
      urlRequest.httpBody = try await Data(collecting: body, upTo: Self.requestBodyLimit)
    }
    let (bytes, response) = try await session.bytes(for: urlRequest)
    guard let http = response as? HTTPURLResponse else { throw TransportFailure.notHTTP }
    guard http.expectedContentLength <= Int64(Self.responseBodyLimit) else { throw TransportFailure.tooLarge }
    var data = Data()
    for try await byte in bytes {
      guard data.count < Self.responseBodyLimit else { throw TransportFailure.tooLarge }
      data.append(byte)
    }
    var fields = HTTPFields()
    for (name, value) in http.allHeaderFields {
      guard let name = (name as? String).flatMap({ HTTPField.Name($0) }), let value = value as? String else {
        continue
      }
      fields.append(HTTPField(name: name, value: value))
    }
    return (
      HTTPResponse(status: .init(code: http.statusCode), headerFields: fields), HTTPBody(ArraySlice(data))
    )
  }

  /// The operation's path and query after the base URL, which has no path of its own.
  private static func url(of request: HTTPRequest, on baseURL: URL) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
      let target = URLComponents(string: request.path ?? "")
    else { throw TransportFailure.invalidURL }
    components.percentEncodedPath = target.percentEncodedPath
    components.percentEncodedQuery = target.percentEncodedQuery
    guard let url = components.url else { throw TransportFailure.invalidURL }
    return url
  }

  enum TransportFailure: Error {
    case invalidURL
    case notHTTP
    case tooLarge
  }
}

/// Refuses every redirect: the redirect response itself is the answer, which no operation defines.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
