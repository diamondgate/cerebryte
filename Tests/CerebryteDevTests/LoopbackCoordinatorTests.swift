import Foundation
import Hummingbird
import Synchronization
import Testing

@testable import cerebryte_dev

/// `--send` reaches a coordinator on this machine only.
/// Only a loopback address literal, as the worker takes: a name such as `localhost` could resolve anywhere.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyALoopbackCoordinatorIsSentTo() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSendKeepsNothingAndGoesThroughNoProxy() throws {
  let base = URLSessionConfiguration.ephemeral
  base.connectionProxyDictionary = [kCFNetworkProxiesHTTPEnable: 1, kCFNetworkProxiesHTTPProxy: "192.0.2.1"]
  let configuration = LoopbackCoordinator.hardened(base)
  #expect(configuration.connectionProxyDictionary?.isEmpty == true)
  #expect(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies)
  #expect(configuration.urlCache == nil && configuration.urlCredentialStorage == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

/// An answer larger than any a coordinator sends is refused rather than read without bound.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anOversizedAnswerIsRefused() async throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAnswerIsReadInPiecesUpToTheLimit() async throws {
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

/// A redirect is answered as it came, never followed: it could lead off this machine. Against a real server: a stub
/// of the URL loading system that redirects never completes on some macOS releases once the redirect is refused.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSendFollowsNoRedirect() async throws {
  let server = RedirectingServer()
  try await server.serving(from: "/directory", to: "/elsewhere") { address in
    let answer = try await LoopbackCoordinator(address).send(Data(), to: "/directory")
    #expect(answer.status == 307)
    #expect(answer.body != Data("followed".utf8))
  }
  #expect(server.requests == ["/directory"])
}

/// A server on a loopback port that answers `from` with a 307 to `to` on the same server, which answers `followed`,
/// and records the path of every request it takes.
final class RedirectingServer: Sendable {
  private let paths = Mutex<[String]>([])

  /// The paths of the requests it took, in order.
  var requests: [String] { paths.withLock { $0 } }

  /// Runs `body` with the server's address, `http://127.0.0.1:<port>`.
  func serving(
    from: String, to: String, _ body: @Sendable (String) async throws -> Void
  ) async throws {
    let router = Router()
    let server = self
    router.post(RouterPath(from)) { request, _ -> Response in
      server.record(request.uri.path)
      return Response(status: .temporaryRedirect, headers: [.location: to])
    }
    router.post(RouterPath(to)) { request, _ -> String in
      server.record(request.uri.path)
      return "followed"
    }
    // Bound to 127.0.0.1 itself: the live test framework binds `localhost`, which can resolve to ::1.
    let (ports, found) = AsyncStream.makeStream(of: Int?.self)
    let application = Application(
      router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)),
      onServerRunning: { channel in
        found.yield(channel.localAddress?.port)
        found.finish()
      })
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask { try await application.runService(gracefulShutdownSignals: []) }
      var running = ports.makeAsyncIterator()
      let port = try #require(await running.next() ?? nil)
      try await body("http://127.0.0.1:\(port)")
      group.cancelAll()
    }
  }

  private func record(_ path: String) { paths.withLock { $0.append(path) } }
}

/// `--send` takes a loopback coordinator, checked before anything is signed.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func sendingIsCheckedBeforeAnythingIsSigned() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func sendingDefaultsToTheCoordinatorsOwnAddress() throws {
  let setStatus = try FleetCommand.SetStatus.parse([
    "--dir", "/fleet", "--id", "mac-1", "--status", "suspended", "--send",
  ])
  #expect(setStatus.sending.coordinator == "http://127.0.0.1:23732")
}
