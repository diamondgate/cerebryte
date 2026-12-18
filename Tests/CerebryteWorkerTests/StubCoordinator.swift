import Foundation
import Synchronization

/// A coordinator stood in for at the URL loading layer: each instance answers requests to its own loopback
/// port, so tests running at once never see each other's requests.
final class StubCoordinator: Sendable {
  struct Reply: Sendable {
    var status: Int
    var headers: [String: String] = ["Content-Type": "application/json"]
    var body = Data()
    /// Answer with a redirect here instead.
    var redirect: URL?
  }

  /// A request as the stub received it.
  struct Received: Sendable {
    let method: String
    let path: String
    let contentType: String?
    let body: Data
  }

  private static let nextPort = Mutex(41_000)
  private static let stubs = Mutex<[Int: StubCoordinator]>([:])

  let port: Int
  private let replies: Mutex<[String: Reply]>
  private let received = Mutex<[Received]>([])

  /// - Parameter replies: by request path.
  init(_ replies: [String: Reply] = [:]) {
    port = Self.nextPort.withLock { port in
      defer { port += 1 }
      return port
    }
    self.replies = Mutex(replies)
    Self.stubs.withLock { $0[port] = self }
  }

  deinit { Self.stubs.withLock { $0[port] = nil } }

  var address: String { "http://127.0.0.1:\(port)" }

  var requests: [Received] { received.withLock { $0 } }

  func reply(to path: String, with reply: Reply) { replies.withLock { $0[path] = reply } }

  fileprivate static func stub(for url: URL?) -> StubCoordinator? {
    guard let port = url?.port else { return nil }
    return stubs.withLock { $0[port] }
  }

  fileprivate func answer(_ request: URLRequest) -> Reply? {
    let path = request.url?.path ?? ""
    received.withLock {
      $0.append(
        Received(
          method: request.httpMethod ?? "", path: path,
          contentType: request.value(forHTTPHeaderField: "Content-Type"), body: Self.body(of: request)))
    }
    return replies.withLock { $0[path] }
  }

  /// The loading system hands a protocol the body as a stream.
  private static func body(of request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { break }
      data.append(contentsOf: buffer[0..<count])
    }
    return data
  }
}

/// Serves every request for a ``StubCoordinator`` port; any other port fails as a refused connection would.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let stub = StubCoordinator.stub(for: url), let reply = stub.answer(request)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    if let target = reply.redirect {
      let response = HTTPURLResponse(
        url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
        headerFields: ["Location": target.absoluteString])
      if let response {
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      }
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: reply.body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
