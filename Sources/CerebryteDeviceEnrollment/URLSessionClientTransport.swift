import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Carries the generated API client's requests over `URLSession`. The session keeps nothing between requests
/// (no cookies, cache or credentials), goes through no proxy, never follows a redirect, which could lead off the
/// device's host, and reads no reply larger than any the API sends.
package final class URLSessionClientTransport: ClientTransport {
  /// The largest request body the worker sends is a heartbeat, well under the coordinator's 64 KiB limit.
  package static let requestBodyLimit = 64 * 1024
  /// Above the largest reply: a heartbeat reply carries at most 1 MiB of rosters, base64-encoded in JSON.
  package static let responseBodyLimit = 4 * 1024 * 1024
  /// How much longer than the longest claim wait a request may go unanswered, so a long poll is never cut short.
  package static let requestTimeoutMargin: TimeInterval = 35
  /// Above the longest request timeout the claim wait's range allows.
  package static let resourceTimeout: TimeInterval = 120

  /// The most a request may send and its reply may hold, and how long either may take.
  package struct Limits: Equatable, Sendable {
    package var requestBodyBytes: Int
    package var responseBodyBytes: Int
    package var requestTimeout: TimeInterval
    package var resourceTimeout: TimeInterval

    package init(
      requestBodyBytes: Int, responseBodyBytes: Int, requestTimeout: TimeInterval,
      resourceTimeout: TimeInterval
    ) {
      self.requestBodyBytes = requestBodyBytes
      self.responseBodyBytes = responseBodyBytes
      self.requestTimeout = requestTimeout
      self.resourceTimeout = resourceTimeout
    }

    /// A worker's: its requests outlast `claimWaitMaximumSeconds`, the longest claim wait it asks for.
    package static func worker(claimWaitMaximumSeconds: Int64) -> Limits {
      Limits(
        requestBodyBytes: requestBodyLimit, responseBodyBytes: responseBodyLimit,
        requestTimeout: TimeInterval(claimWaitMaximumSeconds) + requestTimeoutMargin,
        resourceTimeout: URLSessionClientTransport.resourceTimeout)
    }
  }

  private let session: URLSession
  private let limits: Limits

  /// - Parameters:
  ///   - configuration: the base configuration, hardened before use.
  ///   - claimWaitMaximumSeconds: the longest claim wait the worker asks for.
  package convenience init(
    configuration: URLSessionConfiguration = .ephemeral, claimWaitMaximumSeconds: Int64
  ) {
    self.init(configuration: configuration, limits: .worker(claimWaitMaximumSeconds: claimWaitMaximumSeconds))
  }

  /// - Parameter configuration: the base configuration, hardened before use.
  package init(configuration: URLSessionConfiguration = .ephemeral, limits: Limits) {
    self.limits = limits
    session = URLSession(
      configuration: Self.hardened(configuration, limits: limits), delegate: RedirectRefusal(),
      delegateQueue: nil)
  }

  deinit { session.finishTasksAndInvalidate() }

  package static func hardened(
    _ base: URLSessionConfiguration, claimWaitMaximumSeconds: Int64
  ) -> URLSessionConfiguration {
    hardened(base, limits: .worker(claimWaitMaximumSeconds: claimWaitMaximumSeconds))
  }

  package static func hardened(_ base: URLSessionConfiguration, limits: Limits) -> URLSessionConfiguration {
    // A copy, so the caller's configuration is left as it was; failing that, a new ephemeral one, hardened alike.
    let configuration = base.copy() as? URLSessionConfiguration ?? .ephemeral
    configuration.connectionProxyDictionary = [:]
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.urlCredentialStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.waitsForConnectivity = false
    configuration.timeoutIntervalForRequest = limits.requestTimeout
    configuration.timeoutIntervalForResource = limits.resourceTimeout
    return configuration
  }

  package func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    var urlRequest = URLRequest(url: try Self.url(of: request, on: baseURL))
    urlRequest.httpMethod = request.method.rawValue
    for field in request.headerFields {
      urlRequest.addValue(field.value, forHTTPHeaderField: field.name.canonicalName)
    }
    if let body {
      urlRequest.httpBody = try await Data(collecting: body, upTo: limits.requestBodyBytes)
    }
    let bytes: URLSession.AsyncBytes
    let response: URLResponse
    do {
      (bytes, response) = try await session.bytes(for: urlRequest)
    } catch {
      throw RequestNotSent(error) ?? error
    }
    guard let http = response as? HTTPURLResponse else { throw TransportFailure.notHTTP }
    guard http.expectedContentLength <= Int64(limits.responseBodyBytes) else {
      throw TransportFailure.tooLarge
    }
    var data = Data()
    for try await byte in bytes {
      guard data.count < limits.responseBodyBytes else { throw TransportFailure.tooLarge }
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
