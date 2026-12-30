import CerebryteDeviceEnrollment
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
  let session = URLSession(configuration: URLSessionUpstreamTransport.configuration())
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
  let configuration = URLSessionUpstreamTransport.configuration()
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

/// Each request is bounded in time by the gateway's settings: the whole of it by `model_request_max_seconds`, 1800 by
/// default, from 60 to 3600, and each wait for its next byte by `model_request_idle_seconds`, 300 by default, from 30
/// to 600; URLSession's own bounds, seven days and a minute, are never left in place.
@Test(.timeLimit(.minutes(1))) func eachRequestIsBoundedInTimeByTheSettings() throws {
  let standard = URLSessionUpstreamTransport.configuration()
  #expect(standard.timeoutIntervalForResource == 1_800)
  #expect(standard.timeoutIntervalForRequest == 300)
  var settings = GatewaySettings()
  settings.modelRequestMaxSeconds = 3_600
  settings.modelRequestIdleSeconds = 30
  let changed = URLSessionUpstreamTransport.configuration(settings)
  #expect(changed.timeoutIntervalForResource == 3_600)
  #expect(changed.timeoutIntervalForRequest == 30)
  // The gateway sends through a session under its settings.
  let sent = GatewayServer.upstreamTransport(settings).session.configuration
  #expect(sent.timeoutIntervalForResource == 3_600)
  #expect(sent.timeoutIntervalForRequest == 30)
  for (value, allowed) in [(60, true), (3_600, true), (59, false), (3_601, false)] {
    var settings = GatewaySettings()
    settings.modelRequestMaxSeconds = Int64(value)
    #expect(((try? settings.validate()) != nil) == allowed, "\(value)")
  }
  for (value, allowed) in [(30, true), (600, true), (29, false), (601, false)] {
    var settings = GatewaySettings()
    settings.modelRequestIdleSeconds = Int64(value)
    #expect(((try? settings.validate()) != nil) == allowed, "\(value)")
  }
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
  let configuration = URLSessionUpstreamTransport.configuration()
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
///
/// The request's delegate answers the head from the challenge and ends the body, and the body's end cancels the
/// task, so here the task is gone before the challenge's disposition could send the request again: with that cancel
/// taken out, declining the protection space in place of canceling the challenge sends it twice. The disposition
/// itself, canceled for every challenge but the server's trust, is pinned by
/// `everyChallengeIsCanceledButTheServersTrust`, which drives both delegates directly.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"Basic realm="api""#, #"Digest realm="api", nonce="bm9uY2U=", qop="auth""#, "Negotiate", "NTLM",
  ])
func aChallengingRefusalIsSentOnce(scheme: String) async throws {
  let answer =
    "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: \(scheme)\r\nContent-Type: application/json\r\n"
    + "Content-Length: 16\r\nConnection: close\r\n\r\n{\"type\":\"error\"}"
  let server = try LoopbackServer { _ in .reply(Array(answer.utf8), thenClose: true) }
  defer { server.stop() }
  let transport = URLSessionUpstreamTransport()
  let reply = try await transport.transfer(try server.request(), atMost: 1 << 20)
  #expect(reply.status == 401)
  for try await _ in reply.body {}
  // Long enough for a request sent again to arrive.
  try await Task.sleep(for: .milliseconds(500))
  withExtendedLifetime(transport) {}
  #expect(server.requests == 1)
}

/// A request is sent once even on a kept-alive connection the server lets go as the request reaches it, as a stale
/// connection is let go: the request fails, and nothing is sent again, on that connection or a new one.
@Test(.timeLimit(.minutes(1))) func aRequestOnAConnectionLetGoIsNotSentAgain() async throws {
  let ok = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
  let server = try LoopbackServer { request in
    request == 2 ? .closeAtHead : .reply(Array(ok.utf8), thenClose: false)
  }
  defer { server.stop() }
  let transport = URLSessionUpstreamTransport()
  let first = try await transport.transfer(try server.request(), atMost: 1 << 20)
  #expect(first.status == 200)
  for try await _ in first.body {}
  await #expect(throws: (any Error).self) {
    let second = try await transport.transfer(try server.request(), atMost: 1 << 20)
    for try await _ in second.body {}
  }
  // Long enough for a request sent again to arrive.
  try await Task.sleep(for: .milliseconds(500))
  withExtendedLifetime(transport) {}
  #expect(server.connections == 1, "the second request went on a new connection")
  #expect(server.requests == 2)
}

/// A provider that sends nothing ends the request once the idle bound passes, before any head: the request ends
/// `upstream_unreachable`. One that sends its head and some of the body, then nothing, ends it partway through: the
/// request ends `upstream_cut`, with the bytes that came. One that keeps sending ends it at the whole request's
/// bound, `upstream_cut` too.
@Test(.timeLimit(.minutes(1))) func aRequestPastItsTimeEndsByWhatHadCome() async throws {
  let head = Array(
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100000\r\n\r\n".utf8)
  let ping = Array("event: ping\n\n".utf8)
  let stalls = LoopbackServer.Answer.trickle(head: head, chunk: ping, times: 3, every: 100_000)
  let keepsOn = LoopbackServer.Answer.trickle(head: head, chunk: ping, times: 1_000, every: 200_000)
  let cases: [(LoopbackServer.Answer, ModelRequestEnd, Bool)] = [
    (.silence, .upstreamUnreachable, false), (stalls, .upstreamCut, true), (keepsOn, .upstreamCut, true),
  ]
  for (answer, end, hasBytes) in cases {
    let server = try LoopbackServer { _ in answer }
    defer { server.stop() }
    let configuration = URLSessionUpstreamTransport.configuration()
    configuration.timeoutIntervalForRequest = 1
    configuration.timeoutIntervalForResource = 3
    let transport = LoopbackTransport(
      server: server, transport: URLSessionUpstreamTransport(configuration: configuration))
    let client = try UpstreamClient(
      transport: transport, credentials: FakeCredentials([fakeCredential]),
      alerts: AlertSink(
        metrics: MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0), clock: SystemWallClock(),
        logger: CapturedLog().logger),
      logger: CapturedLog().logger)
    let log = ModelReplyLog(maximumBytes: 1 << 20)
    let route = try #require(try GatewayScene.routes.routes.first)
    let body = Data(#"{"model":"\#(route.model)","max_tokens":1,"stream":true,"messages":[]}"#.utf8)
    let started = Date()
    await client.send(
      try ProviderRequest.checking(body, on: route, version: "2023-06-01", betas: []), into: log)
    let took = Date().timeIntervalSince(started)
    let reply = log.snapshot
    #expect(reply.end == end, "\(answer)")
    #expect(reply.upstream?.status == (hasBytes ? 200 : nil), "\(answer)")
    #expect(reply.bytes.isEmpty == !hasBytes, "\(answer)")
    // The bounds are 1 s idle and 3 s for the whole request; a provider that kept sending would otherwise run about
    // 200 s, so this leaves room for a loaded suite and still catches a bound not applied.
    #expect(took < 30, "\(answer) took \(took) s")
    #expect(server.requests == 1, "\(answer)")
  }
}

/// A running request never abandoned holds its place no longer than the gateway's time bound on it and, its end
/// unread, the retention after: the bound ends it, `upstream_cut` for a provider that keeps sending, and its log is
/// let go the retention after, so a start is taken in its place, and a read gives its end alone.
@Test(.timeLimit(.minutes(1))) func aRunningRequestHoldsItsPlaceNoLongerThanItsBoundAndTheRetention()
  async throws
{
  let head = Array(
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100000\r\n\r\n".utf8)
  let server = try LoopbackServer { _ in
    .trickle(head: head, chunk: Array("event: ping\n\n".utf8), times: 1_000, every: 100_000)
  }
  defer { server.stop() }
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  // Below its range, which only a start's check of the settings holds it to, so the bound passes in seconds.
  settings.modelRequestMaxSeconds = 2
  let database = try scene.enrolled()
  let gateway = try scene.composed(
    on: database, settings: settings,
    upstream: LoopbackTransport(server: server, transport: GatewayServer.upstreamTransport(settings)))
  defer { gateway.requests.endAll(because: .stopped) }
  func row(_ id: UUID) throws -> String? {
    try ModelRequestRows.row(signer: Fleet.laptop, uniqueID: id, in: database)?.state
  }
  let id = try gateway.requests.start(try scene.start(), version: allowedVersion, betas: [], by: Fleet.laptop)
    .get()
  let text = ModelRequests.text(of: id)
  let clock = ContinuousClock()
  let deadline = clock.now + .seconds(20)
  // Neither read, so only its bound and the retention after it let its place go, nor abandoned, since no guarded
  // time passes meanwhile.
  while try row(id) == ModelRequestRows.running, clock.now < deadline {
    try await Task.sleep(for: .milliseconds(50))
    gateway.requests.sweep()
  }
  #expect(try row(id) == "upstream_cut")
  // The roster checkpoint delivered again, so the bound for secret-bearing work holds whatever time passed.
  _ = try gateway.roster.receive(
    DeliveredRosters(
      rosters: [], rosterVersion: scene.roster.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: scene.roster)))
  let next = try scene.start(issuedAt: scene.clock.unixSeconds)
  #expect(
    gateway.requests.start(next, version: allowedVersion, betas: [], by: Fleet.laptop)
      == .failure(.overCapacity))
  scene.clock.advance(by: TimeInterval(settings.modelReplyRetentionSeconds))
  gateway.requests.sweep()
  let cut = try await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
  #expect(cut.bytes.isEmpty && cut.end == .upstreamCut && cut.length != nil)
  #expect(throws: Never.self) {
    try gateway.requests.start(
      try scene.start(issuedAt: scene.clock.unixSeconds), version: allowedVersion, betas: [], by: Fleet.laptop
    ).get()
  }
}

/// A transport that sends each request to the test's server, over plain HTTP on the loopback address, in place of
/// the provider, through the gateway's own URLSession transport.
/// A request to a port nothing listens on sends no byte, and fails ``UpstreamTransportError/notSent``, so it is charged
/// nothing; one whose head a server read, let go there or left unanswered past the idle bound, fails as one that may
/// have reached the provider. The task's metrics, which come before its end, tell them apart.
@Test(.timeLimit(.minutes(1))) func onlyARequestNoByteOfWhichWasSentFailsAsNotSent() async throws {
  let configuration = URLSessionUpstreamTransport.configuration()
  configuration.timeoutIntervalForRequest = 1
  let transport = URLSessionUpstreamTransport(configuration: configuration)
  let stopped = try LoopbackServer { _ in .silence }
  stopped.stop()
  var unreachable = try stopped.request()
  unreachable.url = URL(string: "http://127.0.0.1:\(try closedPort())/v1/messages")
  for _ in 0..<3 {
    await #expect(throws: UpstreamTransportError.notSent) {
      _ = try await transport.transfer(unreachable, atMost: 1 << 20)
    }
  }
  for answer in [LoopbackServer.Answer.closeAtHead, .silence] {
    let server = try LoopbackServer { _ in answer }
    defer { server.stop() }
    do {
      _ = try await transport.transfer(try server.request(), atMost: 1 << 20)
      Issue.record("\(answer) answered a head")
    } catch {
      #expect(error as? UpstreamTransportError != .notSent, "\(answer)")
    }
    #expect(server.requests == 1, "\(answer)")
  }
}

/// A request counts as never sent only when its task's metrics came and show no byte sent, and the task counts no
/// body byte sent: with no metrics, or any byte counted, it may have reached the provider.
@Test(.timeLimit(.minutes(1))) func onlyMetricsThatShowNoByteSentMakeARequestUnsent() {
  #expect(ReplyDelegate.sentNothing(metricsShowSent: false, bodyBytesSent: 0))
  #expect(!ReplyDelegate.sentNothing(metricsShowSent: nil, bodyBytesSent: 0))
  #expect(!ReplyDelegate.sentNothing(metricsShowSent: true, bodyBytesSent: 0))
  #expect(!ReplyDelegate.sentNothing(metricsShowSent: false, bodyBytesSent: 1))
  #expect(!ReplyDelegate.sentNothing(metricsShowSent: nil, bodyBytesSent: 1))
}

/// A loopback port that was bound and let go, so nothing listens on it.
private func closedPort() throws -> UInt16 {
  let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
  guard socket >= 0 else { throw POSIXError(.EMFILE) }
  defer { close(socket) }
  var address = sockaddr_in()
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  var length = socklen_t(MemoryLayout<sockaddr_in>.size)
  let named = withUnsafeMutablePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
    }
  }
  guard named else { throw POSIXError(.EADDRNOTAVAIL) }
  return UInt16(bigEndian: address.sin_port)
}

private struct LoopbackTransport: UpstreamTransport {
  let server: LoopbackServer
  let transport: URLSessionUpstreamTransport

  func send(_ request: URLRequest, atMost maximumBytes: Int) async throws -> UpstreamReply {
    var local = request
    local.url = try server.request().url
    return try await transport.transfer(local, atMost: maximumBytes)
  }
}

/// An HTTP/1.1 server on the loopback address that answers each request as `answer` says, by its number from 1, and
/// counts the requests whose head reaches it and the connections they come on. Its sockets are closed only by the
/// threads that use them, so no number is closed while another thread may still use it, and none of them raises
/// `SIGPIPE` in the test process.
final class LoopbackServer: Sendable {
  enum Answer: Sendable {
    /// `bytes`, once the whole request is read, then the connection is closed, or kept for the next request.
    case reply([UInt8], thenClose: Bool)
    /// The connection is closed as soon as the request's head is read, as a stale connection is.
    case closeAtHead
    /// Nothing, ever, until the client lets the connection go or the server stops.
    case silence
    /// `head` once the request is read, then `chunk` `times` times, `every` microseconds apart, then nothing.
    case trickle(head: [UInt8], chunk: [UInt8], times: Int, every: useconds_t)
  }

  let port: UInt16
  private let counted = Counted()

  private final class Counted: Sendable {
    let requests = Mutex(0)
    let connections = Mutex(0)
    let isStopped = Mutex(false)
  }

  init(answering answer: @escaping @Sendable (_ request: Int) -> Answer) throws {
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
    Thread.detachNewThread {
      defer { close(listening) }
      while !counted.isStopped.withLock({ $0 }) {
        guard Self.isReadable(listening) else { continue }
        let connection = accept(listening, nil, nil)
        guard connection >= 0 else { continue }
        counted.connections.withLock { $0 += 1 }
        var on: Int32 = 1
        _ = setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread.detachNewThread {
          defer { close(connection) }
          Self.serve(connection, counted: counted, answer: answer)
        }
      }
    }
  }

  /// The requests whose head reached it so far.
  var requests: Int { counted.requests.withLock { $0 } }
  /// The connections it took so far.
  var connections: Int { counted.connections.withLock { $0 } }

  /// Takes no more connections, and lets go of those it holds, within moments.
  func stop() { counted.isStopped.withLock { $0 = true } }

  /// A POST of a small body to the server, with a fake credential.
  func request() throws -> URLRequest {
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/messages")))
    request.httpMethod = "POST"
    request.httpBody = Data(#"{"model":"model-large"}"#.utf8)
    request.setValue("test-credential-not-real", forHTTPHeaderField: "x-api-key")
    return request
  }

  /// Reads each request on `connection`, its head and then as many bytes as its Content-Length says, and answers it.
  private static func serve(
    _ connection: Int32, counted: Counted, answer: @Sendable (Int) -> Answer
  ) {
    var pending: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    while !counted.isStopped.withLock({ $0 }) {
      guard isReadable(connection) else { continue }
      let read = Darwin.read(connection, &buffer, buffer.count)
      guard read > 0 else { return }
      pending += buffer[0..<read]
      while let end = headEnd(in: pending) {
        let head = String(decoding: pending[..<end], as: UTF8.self).lowercased()
        let bodyCount =
          head.split(separator: "\r\n").compactMap { line -> Int? in
            guard line.hasPrefix("content-length:") else { return nil }
            return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
          }.first ?? 0
        let number = counted.requests.withLock { requests in
          requests += 1
          return requests
        }
        let reply = answer(number)
        if case .closeAtHead = reply { return }
        // The rest of the request, then the answer.
        while pending.count < end + 4 + bodyCount {
          guard !counted.isStopped.withLock({ $0 }) else { return }
          guard isReadable(connection) else { continue }
          let more = Darwin.read(connection, &buffer, buffer.count)
          guard more > 0 else { return }
          pending += buffer[0..<more]
        }
        pending.removeFirst(end + 4 + bodyCount)
        switch reply {
        case .reply(let bytes, let thenClose):
          guard write(bytes, to: connection), !thenClose else { return }
        case .closeAtHead: return
        case .silence:
          while !counted.isStopped.withLock({ $0 }) {
            guard isReadable(connection) else { continue }
            guard Darwin.read(connection, &buffer, buffer.count) > 0 else { return }
          }
          return
        case .trickle(let head, let chunk, let times, let every):
          guard write(head, to: connection) else { return }
          for _ in 0..<times {
            guard !counted.isStopped.withLock({ $0 }), write(chunk, to: connection) else { return }
            usleep(every)
          }
          while !counted.isStopped.withLock({ $0 }) {
            guard isReadable(connection) else { continue }
            guard Darwin.read(connection, &buffer, buffer.count) > 0 else { return }
          }
          return
        }
      }
    }
  }

  /// Whether `socket` has something to read, or has ended, within 20 ms.
  private static func isReadable(_ socket: Int32) -> Bool {
    var waiting = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
    return poll(&waiting, 1, 20) > 0
  }

  private static func write(_ bytes: [UInt8], to connection: Int32) -> Bool {
    bytes.withUnsafeBytes { Darwin.write(connection, $0.baseAddress, $0.count) } == bytes.count
  }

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
