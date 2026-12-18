import Foundation

/// **Development only.** A coordinator on this machine that `--send` hands a signed object to. Nothing reaches any
/// other host: the tool signs with keys that only a development fleet trusts, and talks to its own coordinator.
struct LoopbackCoordinator {
  private static let loopbackHosts: Set<String> = ["127.0.0.1", "::1", "localhost"]
  private static let signedObjectMediaType = "application/vnd.cerebryte.signed-object"

  let url: URL

  init(_ address: String) throws {
    guard let url = URL(string: address), url.scheme == "http", let host = url.host(percentEncoded: false),
      Self.loopbackHosts.contains(host), url.user == nil, url.query == nil,
      url.path.isEmpty || url.path == "/"
    else { throw DevelopmentFleetError.coordinatorNotLoopback(address) }
    self.url = url
  }

  /// POSTs `object` to `path`, answering the status and body.
  func send(_ object: Data, to path: String) async throws -> (status: Int, body: Data) {
    var request = URLRequest(url: url.appending(path: path))
    request.httpMethod = "POST"
    request.timeoutInterval = 30
    request.setValue(Self.signedObjectMediaType, forHTTPHeaderField: "Content-Type")
    request.httpBody = object
    let (body, response) = try await URLSession.shared.data(for: request, delegate: NoRedirects())
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (http.statusCode, body)
  }
}

/// A redirect is answered as it came, never followed: it could lead off this machine.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? { nil }
}
