import Foundation
import Testing

@testable import cerebryte_dev

/// `--send` reaches a coordinator on this machine only.
/// Only a loopback address literal, as the worker takes: a name such as `localhost` could resolve anywhere.
@Test(.timeLimit(.minutes(1))) func onlyALoopbackCoordinatorIsSentTo() throws {
  for (address, url) in [
    ("http://127.0.0.1:8080", "http://127.0.0.1:8080"), ("http://[::1]:8080", "http://[::1]:8080"),
    ("http://127.0.0.1:1/", "http://127.0.0.1:1"),
  ] {
    #expect(try LoopbackCoordinator(address).url.absoluteString == url)
  }
  for address in [
    "https://127.0.0.1:8080", "http://10.0.0.2:8080", "http://example.com", "http://user@127.0.0.1:8080",
    "http://127.0.0.1:8080/api", "http://127.0.0.1:8080?x=1", "127.0.0.1:8080", "", "http://localhost:9000",
    "http://127.1:8080", "http://[::ffff:127.0.0.1]:8080",
  ] {
    #expect(throws: DevelopmentFleetError.coordinatorNotLoopback(address)) {
      try LoopbackCoordinator(address)
    }
  }
}

/// The session keeps nothing between requests and goes through no proxy, as the worker's does.
@Test(.timeLimit(.minutes(1))) func aSendKeepsNothingAndGoesThroughNoProxy() throws {
  let base = URLSessionConfiguration.ephemeral
  base.connectionProxyDictionary = [kCFNetworkProxiesHTTPEnable: 1, kCFNetworkProxiesHTTPProxy: "192.0.2.1"]
  let configuration = LoopbackCoordinator.hardened(base)
  #expect(configuration.connectionProxyDictionary?.isEmpty == true)
  #expect(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies)
  #expect(configuration.urlCache == nil && configuration.urlCredentialStorage == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

/// An answer larger than any a coordinator sends is refused rather than read without bound.
@Test(.timeLimit(.minutes(1))) func anOversizedAnswerIsRefused() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [OversizedReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  await #expect(throws: DevelopmentFleetError.answerTooLarge("http://127.0.0.1:9/directory")) {
    _ = try await coordinator.send(Data(), to: "/directory")
  }
}

/// Answers every request with a body one byte over the limit.
private final class OversizedReply: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(count: LoopbackCoordinator.answerLimit + 1))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// An answer is read as it arrives, in pieces: one of exactly the limit is read whole, and one byte more is refused.
@Test(.timeLimit(.minutes(1))) func anAnswerIsReadInPiecesUpToTheLimit() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [ChunkedReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  let answer = try await coordinator.send(Data(), to: "/at-limit")
  #expect(answer.status == 200)
  #expect(answer.body == ChunkedReply.body(count: LoopbackCoordinator.answerLimit))
  await #expect(throws: DevelopmentFleetError.answerTooLarge("http://127.0.0.1:9/over-limit")) {
    _ = try await coordinator.send(Data(), to: "/over-limit")
  }
}

/// Answers with a body of the limit, or one byte over it for `/over-limit`, in four pieces.
private final class ChunkedReply: URLProtocol, @unchecked Sendable {
  static func body(count: Int) -> Data { Data((0..<count).map { UInt8($0 % 251) }) }

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    let body = Self.body(count: LoopbackCoordinator.answerLimit + (url.path == "/over-limit" ? 1 : 0))
    let piece = body.count / 4 + 1
    for start in stride(from: 0, to: body.count, by: piece) {
      client?.urlProtocol(self, didLoad: body.subdata(in: start..<min(start + piece, body.count)))
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// A redirect is answered as it came, never followed: it could lead off this machine.
@Test(.timeLimit(.minutes(1))) func aSendFollowsNoRedirect() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [RedirectingReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  let answer = try await coordinator.send(Data(), to: "/directory")
  #expect(answer.status == 307)
  #expect(answer.body != Data("followed".utf8))
}

/// Redirects `/directory` to `/elsewhere`, which answers `followed`.
private final class RedirectingReply: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let elsewhere = URL(string: "http://127.0.0.1:9/elsewhere"),
      let redirect = HTTPURLResponse(
        url: url, statusCode: 307, httpVersion: "HTTP/1.1",
        headerFields: ["Location": elsewhere.absoluteString]),
      let followed = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    if url.path == "/directory" {
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: elsewhere), redirectResponse: redirect)
    } else {
      client?.urlProtocol(self, didReceive: followed, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("followed".utf8))
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// `--send` takes a loopback coordinator, checked before anything is signed.
@Test(.timeLimit(.minutes(1))) func sendingIsCheckedBeforeAnythingIsSigned() throws {
  let setStatus = ["--dir", "/fleet", "--id", "mac-1", "--status", "suspended"]
  _ = try FleetCommand.SetStatus.parse(setStatus)
  _ = try FleetCommand.SetStatus.parse(setStatus + ["--send", "--coordinator", "http://[::1]:8080"])
  for coordinator in ["https://127.0.0.1:8080", "http://192.0.2.1:8080", "http://localhost:8080"] {
    #expect(throws: (any Error).self) {
      try FleetCommand.SetStatus.parse(setStatus + ["--send", "--coordinator", coordinator])
    }
  }
}

/// Without `--coordinator`, `--send` reaches a coordinator started with its defaults.
@Test(.timeLimit(.minutes(1))) func sendingDefaultsToTheCoordinatorsOwnAddress() throws {
  let setStatus = try FleetCommand.SetStatus.parse([
    "--dir", "/fleet", "--id", "mac-1", "--status", "suspended", "--send",
  ])
  #expect(setStatus.sending.coordinator == "http://127.0.0.1:23732")
}
