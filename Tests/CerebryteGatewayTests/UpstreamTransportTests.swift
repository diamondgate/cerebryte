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

/// Every authentication challenge is answered with nothing offered for its protection space, so its 401 comes
/// through, but the server's trust, which the system's default evaluation decides.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (NSURLAuthenticationMethodHTTPBasic, URLSession.AuthChallengeDisposition.rejectProtectionSpace),
    (NSURLAuthenticationMethodHTTPDigest, .rejectProtectionSpace),
    (NSURLAuthenticationMethodNTLM, .rejectProtectionSpace),
    (NSURLAuthenticationMethodNegotiate, .rejectProtectionSpace),
    (NSURLAuthenticationMethodClientCertificate, .rejectProtectionSpace),
    (NSURLAuthenticationMethodHTMLForm, .rejectProtectionSpace),
    (NSURLAuthenticationMethodDefault, .rejectProtectionSpace),
    (NSURLAuthenticationMethodServerTrust, .performDefaultHandling),
  ])
func everyChallengeOffersNothingButTheServersTrust(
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
  let atSession = Answered<URLSession.AuthChallengeDisposition>()
  RefusingDelegate().urlSession(session, didReceive: challenge(method)) { disposition, _ in
    atSession.set(disposition)
  }
  #expect(atSession.answer == disposition)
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
/// before it gives the answer.
final class BasicChallengeProtocol: StubProtocol, @unchecked Sendable {
  override func startLoading() {
    let space = URLProtectionSpace(
      host: "api.anthropic.com", port: 443, protocol: "https", realm: "api",
      authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
    client?.urlProtocol(
      self,
      didReceive: URLAuthenticationChallenge(
        protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil,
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

/// A 401 that asks for a credential reaches the client as a 401, so the 401 rule holds: the credential is read once
/// more and held refused, and nothing is offered for the challenge.
@Test(.timeLimit(.minutes(1))) func aChallengingRefusalIsAThe401Rule() async throws {
  let transport = stubbed(BasicChallengeProtocol.self)
  let url = try #require(ModelDialect.anthropicMessages.destination)
  let reply = try await transport.send(URLRequest(url: url), atMost: 1 << 20)
  #expect(reply.status == 401)
  var body = Data()
  for try await chunk in reply.body { body.append(chunk) }
  #expect(body == Data(#"{"type":"error"}"#.utf8))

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
