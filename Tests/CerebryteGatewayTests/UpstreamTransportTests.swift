import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// The URLSession transport (docs/spec/gateway.md, "The provider"): its delegates are driven directly, so nothing
// reaches a network.

/// What a delegate answered.
private final class Answered<Value: Sendable>: Sendable {
  private let value = Mutex<Value?>(nil)
  var answer: Value? { value.withLock { $0 } }
  func set(_ answer: Value) { value.withLock { $0 = answer } }
}

private final class Sender: NSObject, URLAuthenticationChallengeSender {
  func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
  func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
  func cancel(_ challenge: URLAuthenticationChallenge) {}
}

private func challenge(_ method: String) -> URLAuthenticationChallenge {
  URLAuthenticationChallenge(
    protectionSpace: URLProtectionSpace(
      host: "api.anthropic.com", port: 443, protocol: "https", realm: nil, authenticationMethod: method),
    proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
}

/// The session's delegate and a request's, each with a task of the transport's own session that never runs.
private func delegates() throws -> (URLSession, URLSessionDataTask, [any URLSessionTaskDelegate]) {
  let session = URLSession(configuration: URLSessionUpstreamTransport.configuration)
  let url = try #require(ModelDialect.anthropicMessages.destination)
  let task = session.dataTask(with: url)
  return (session, task, [RefusingDelegate(), ReplyDelegate(task: task, maximumBytes: 1 << 20)])
}

/// No redirect is followed: each delegate answers a redirect with no request, so its answer is the reply.
@Test(.timeLimit(.minutes(1)), arguments: [301, 302, 303, 307, 308])
func aRedirectIsNotFollowed(status: Int) throws {
  let (session, task, all) = try delegates()
  defer { session.invalidateAndCancel() }
  let from = try #require(ModelDialect.anthropicMessages.destination)
  let to = try #require(URL(string: "https://example.com/v1/messages"))
  let response = try #require(
    HTTPURLResponse(
      url: from, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["location": "\(to)"]))
  for delegate in all {
    let answered = Answered<URLRequest?>()
    delegate.urlSession?(
      session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: to)
    ) { answered.set($0) }
    let answer = try #require(answered.answer, "\(delegate) did not answer")
    #expect(answer == nil, "\(delegate)")
  }
}

/// Every authentication challenge is canceled, so nothing is sent again for it, but the server's trust, which the
/// system's default evaluation decides.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (NSURLAuthenticationMethodHTTPBasic, URLSession.AuthChallengeDisposition.cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodHTTPDigest, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodNTLM, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodNegotiate, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodClientCertificate, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodHTMLForm, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodDefault, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodServerTrust, .performDefaultHandling),
  ])
func everyChallengeIsCanceledButTheServersTrust(
  method: String, disposition: URLSession.AuthChallengeDisposition
) throws {
  let (session, task, all) = try delegates()
  defer { session.invalidateAndCancel() }
  for delegate in all {
    let atTask = Answered<URLSession.AuthChallengeDisposition>()
    let credential = Answered<Bool>()
    delegate.urlSession?(session, task: task, didReceive: challenge(method)) {
      atTask.set($0)
      credential.set($1 != nil)
    }
    #expect(atTask.answer == disposition, "\(delegate)")
    #expect(credential.answer == false, "\(delegate)")
  }
  // The session's own challenges reach the task's delegate, as nothing handles them at the session.
  #expect(
    !RefusingDelegate().responds(
      to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))))
}

/// The session keeps nothing between requests: no cookies, no cache, no credential storage, no proxy, no header of
/// its own.
@Test(.timeLimit(.minutes(1))) func theSessionKeepsNothing() {
  let configuration = URLSessionUpstreamTransport.configuration
  #expect(configuration.httpCookieStorage == nil)
  #expect(configuration.httpCookieAcceptPolicy == .never)
  #expect(!configuration.httpShouldSetCookies)
  #expect(configuration.urlCache == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
  #expect(configuration.urlCredentialStorage == nil)
  #expect(configuration.httpAdditionalHeaders == nil)
  #expect((configuration.connectionProxyDictionary ?? ["unset": 1]).isEmpty)
  #expect(configuration.tlsMinimumSupportedProtocolVersion == .TLSv12)
}

/// Only HTTPS is sent: any other scheme is refused before anything leaves the process.
@Test(.timeLimit(.minutes(1)), arguments: ["http://api.anthropic.com/v1/messages", "file:///etc/hosts"])
func onlyHTTPSIsSent(address: String) async throws {
  let url = try #require(URL(string: address))
  await #expect(throws: UpstreamTransportError.notHTTPS) {
    try await URLSessionUpstreamTransport().send(URLRequest(url: url), atMost: 1 << 20)
  }
}

/// A protocol that stands in for the network in the transport's own session: each request is answered as the
/// subclass scripts it, and nothing leaves the process.
class StubProtocol: URLProtocol, URLAuthenticationChallengeSender, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  /// Answers with `status`, `headers` and `chunks`, then ends.
  func answer(status: Int, headers: [String: String] = [:], chunks: [Data]) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
    client?.urlProtocolDidFinishLoading(self)
  }

  func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {
    answer(status: 200, chunks: [Data("a credential was offered".utf8)])
  }
  func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { refuse() }
  func cancel(_ challenge: URLAuthenticationChallenge) {
    client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
  }
  func performDefaultHandling(for challenge: URLAuthenticationChallenge) { refuse() }
  func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { refuse() }

  /// What a server that asked for a credential answers when none is given.
  func refuse() {}
}

/// A provider that answers 401 with `WWW-Authenticate: Basic`, which the loading system turns into a challenge
/// that carries the 401 as its failed response, and fails the request once the challenge is canceled.
final class BasicChallengeProtocol: StubProtocol, @unchecked Sendable {
  override func startLoading() {
    let space = URLProtectionSpace(
      host: "api.anthropic.com", port: 443, protocol: "https", realm: "api",
      authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
    client?.urlProtocol(
      self,
      didReceive: URLAuthenticationChallenge(
        protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
        failureResponse: HTTPURLResponse(
          url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 401, httpVersion: "HTTP/1.1",
          headerFields: ["www-authenticate": #"Basic realm="api""#, "content-type": "application/json"]),
        error: nil,
        sender: self))
  }

  override func refuse() {
    answer(
      status: 401, headers: ["www-authenticate": #"Basic realm="api""#, "content-type": "application/json"],
      chunks: [Data(#"{"type":"error"}"#.utf8)])
  }
}

/// A provider that answers 200 with ten chunks of 1000 bytes, 50 ms apart, so each arrives on its own.
final class LongReplyProtocol: StubProtocol, @unchecked Sendable {
  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    for _ in 0..<10 {
      usleep(50_000)
      client?.urlProtocol(self, didLoad: Data(repeating: 0x61, count: 1000))
    }
    client?.urlProtocolDidFinishLoading(self)
  }
}

private func stubbed(_ protocolClass: AnyClass) -> URLSessionUpstreamTransport {
  let configuration = URLSessionUpstreamTransport.configuration
  configuration.protocolClasses = [protocolClass]
  return URLSessionUpstreamTransport(configuration: configuration)
}

/// A 401 that asks for a credential reaches the client as a 401, its head from the challenge and no body, so the
/// 401 rule holds: the credential is read once more and held refused, and the challenge is canceled.
@Test(.timeLimit(.minutes(1))) func aChallengingRefusalIsAThe401Rule() async throws {
  let transport = stubbed(BasicChallengeProtocol.self)
  let url = try #require(ModelDialect.anthropicMessages.destination)
  let reply = try await transport.send(URLRequest(url: url), atMost: 1 << 20)
  #expect(reply.status == 401)
  #expect(reply.headers["www-authenticate"] == #"Basic realm="api""#)
  var body = Data()
  for try await chunk in reply.body { body.append(chunk) }
  #expect(body.isEmpty)

  let log = CapturedLog()
  let metrics = MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0)
  let credentials = FakeCredentials([fakeCredential])
  let client = try UpstreamClient(
    transport: transport, credentials: credentials,
    alerts: AlertSink(metrics: metrics, clock: SystemWallClock(), logger: log.logger), logger: log.logger)
  let replyLog = ModelReplyLog(maximumBytes: 1 << 20)
  let route = try #require(try GatewayScene.routes.routes.first)
  let body2 = Data(#"{"model":"\#(route.model)","max_tokens":1,"stream":true,"messages":[]}"#.utf8)
  await client.send(
    try ProviderRequest.checking(body2, on: route, version: "2023-06-01", betas: []), into: replyLog)
  #expect(replyLog.snapshot == ModelReply(bytes: Data(), upstream: nil, end: .credentialRefused))
  #expect(credentials.reads == 2)
  #expect(log.entries("model_credential_refused").count == 1)
}

/// A body past the most is let go as it arrives: the stream holds the chunks up to the one past the most, then
/// ends as too large, whatever reads it, before the rest came. The loading system may join chunks that arrive
/// together, so only the bound is held: everything before the last chunk is within the most.
@Test(.timeLimit(.minutes(1))) func aReplyPastItsMostIsLetGoAsItArrives() async throws {
  let url = try #require(ModelDialect.anthropicMessages.destination)
  // The transport is held while the reply is read: letting it go ends its session, and the reply with it.
  let transport = stubbed(LongReplyProtocol.self)
  let reply = try await transport.send(URLRequest(url: url), atMost: 2_500)
  var counts: [Int] = []
  await #expect(throws: UpstreamTransportError.replyTooLarge) {
    for try await chunk in reply.body { counts.append(chunk.count) }
  }
  withExtendedLifetime(transport) {}
  let total = counts.reduce(0, +)
  #expect(total > 2_500)
  #expect(total - (counts.last ?? 0) <= 2_500)
  #expect(total < 10_000)
}

/// A 401 that asks for a credential, by any scheme, is sent once: the system sends nothing again for the challenge,
/// with the body and credential header or without them. A server of the test's own, on the loopback address, counts
/// what reaches it; the credential it is sent is a fake.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"Basic realm="api""#, #"Digest realm="api", nonce="bm9uY2U=", qop="auth""#, "Negotiate", "NTLM",
  ])
func aChallengingRefusalIsSentOnce(scheme: String) async throws {
  let server = try CountingServer(answering: scheme)
  defer { server.stop() }
  let transport = URLSessionUpstreamTransport()
  var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/v1/messages")))
  request.httpMethod = "POST"
  request.httpBody = Data(#"{"model":"model-large"}"#.utf8)
  request.setValue("test-credential-not-real", forHTTPHeaderField: "x-api-key")
  let reply = try await transport.transfer(request, atMost: 1 << 20)
  #expect(reply.status == 401)
  for try await _ in reply.body {}
  // Long enough for a request sent again to arrive.
  try await Task.sleep(for: .milliseconds(500))
  withExtendedLifetime(transport) {}
  #expect(server.requests == 1)
}

/// An HTTP/1.1 server on the loopback address that answers every request 401, asking for a credential by `scheme`,
/// and closes the connection, as a server that refuses a request may, and counts the requests that reach it, on as
/// many connections as come. Its sockets are closed only by the threads that use them, so no number is closed
/// while another thread may still use it, and none of them raises `SIGPIPE` in the test process.
final class CountingServer: Sendable {
  let port: UInt16
  private let counted = Counted()

  private final class Counted: Sendable {
    let value = Mutex(0)
    let isStopped = Mutex(false)
  }

  init(answering scheme: String) throws {
    let listening = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard listening >= 0 else { throw POSIXError(.EMFILE) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
        bind(listening, pointer, length) == 0 && listen(listening, 8) == 0
          && getsockname(listening, pointer, &length) == 0
      }
    }
    guard bound else {
      close(listening)
      throw POSIXError(.EADDRNOTAVAIL)
    }
    port = UInt16(bigEndian: address.sin_port)
    let counted = counted
    let answer = Array(
      ("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: \(scheme)\r\nContent-Type: application/json\r\n"
        + "Content-Length: 16\r\nConnection: close\r\n\r\n{\"type\":\"error\"}").utf8)
    Thread.detachNewThread {
      defer { close(listening) }
      while !counted.isStopped.withLock({ $0 }) {
        var waiting = pollfd(fd: listening, events: Int16(POLLIN), revents: 0)
        guard poll(&waiting, 1, 20) > 0 else { continue }
        let connection = accept(listening, nil, nil)
        guard connection >= 0 else { continue }
        var on: Int32 = 1
        _ = setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread.detachNewThread {
          defer { close(connection) }
          var pending: [UInt8] = []
          var buffer = [UInt8](repeating: 0, count: 4096)
          while true {
            let read = Darwin.read(connection, &buffer, buffer.count)
            guard read > 0 else { return }
            pending += buffer[0..<read]
            // Each request whole: its head, then as many bytes as its Content-Length says.
            while let end = Self.headEnd(in: pending) {
              let head = String(decoding: pending[..<end], as: UTF8.self).lowercased()
              let bodyCount =
                head.split(separator: "\r\n").compactMap { line -> Int? in
                  guard line.hasPrefix("content-length:") else { return nil }
                  return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
                }.first ?? 0
              guard pending.count >= end + 4 + bodyCount else { break }
              pending.removeFirst(end + 4 + bodyCount)
              counted.value.withLock { $0 += 1 }
              _ = answer.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
              return
            }
          }
        }
      }
    }
  }

  /// The requests that reached it so far.
  var requests: Int { counted.value.withLock { $0 } }

  /// Takes no more connections; its socket is closed within moments.
  func stop() { counted.isStopped.withLock { $0 = true } }

  private static func headEnd(in bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    for index in 0...(bytes.count - 4)
    where bytes[index] == 0x0D && bytes[index + 1] == 0x0A && bytes[index + 2] == 0x0D
      && bytes[index + 3] == 0x0A
    {
      return index
    }
    return nil
  }
}
