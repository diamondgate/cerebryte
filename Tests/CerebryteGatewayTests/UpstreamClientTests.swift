import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteGateway

// The upstream client (docs/spec/gateway.md, "The provider"), over a fake transport: nothing reaches a network.

/// A fixed fake value: never a real credential.
let fakeCredential = "test-credential-not-real"
private let otherFakeCredential = "test-credential-not-real-either"

private let prices = ModelPrices(input: 1, output: 2, cacheWrite: 3, cacheRead: 4)
private let route = ModelRoute(
  name: "claude-opus", dialect: .anthropicMessages, model: "model-large", maxTokens: 32_000, prices: prices,
  versions: ["2023-06-01"], betas: ["beta-a", "beta-b"])
private let received = Data(
  #"{ "model":"model-large","max_tokens":10,"stream":true,"messages":[{"role":"user","content":"caf\u00e9"}] }"#
    .utf8)

private func request(betas: [String] = []) throws -> ProviderRequest {
  try ProviderRequest.checking(received, on: route, version: "2023-06-01", betas: betas)
}

/// A credential source that gives its values in turn, the last one again once at it, or, once out of them, throws
/// `error`.
final class FakeCredentials: CredentialSource {
  private let values: Mutex<[String]>
  private let error: CredentialReadError?
  private let count = Mutex(0)
  private let gave = Mutex<[ModelCredential]>([])
  /// Checked as each read begins.
  private let checking: (@Sendable () -> Void)?

  init(
    _ values: [String], thenThrows error: CredentialReadError? = nil, checking: (@Sendable () -> Void)? = nil
  ) {
    self.values = Mutex(values)
    self.error = error
    self.checking = checking
  }

  var reads: Int { count.withLock { $0 } }
  /// Every credential given, in turn.
  var given: [ModelCredential] { gave.withLock { $0 } }

  func read() throws(CredentialReadError) -> ModelCredential {
    checking?()
    count.withLock { $0 += 1 }
    let (value, error) = (values.withLock { $0.first }, self.error)
    values.withLock { values in
      if values.count > 1 || error != nil, !values.isEmpty { values.removeFirst() }
    }
    guard let value, let credential = ModelCredential(Data(value.utf8)) else { throw error ?? .missing }
    gave.withLock { $0.append(credential) }
    return credential
  }
}

/// A transport whose replies are scripted, one for each request in turn, recording each request it is given.
final class FakeTransport: UpstreamTransport {
  enum Script: Sendable {
    /// A head, then these chunks, then the end, or `error` after them.
    case reply(status: Int, headers: [String: String], chunks: [Data], error: URLError? = nil)
    /// No head: the transport fails, and the request may have reached the provider.
    case unreachable
    /// No head, and the transport knows no byte of the request was sent.
    case notSent
    /// A head, then chunks for as long as the reader reads.
    case endless(status: Int)
    /// No head until the request is stopped, and then no byte of it sent, as a transport stopped while it connects
    /// may report.
    case notSentOnceStopped
  }

  private let scripts: Mutex<[Script]>
  private let sent = Mutex<[URLRequest]>([])
  private let most = Mutex<[Int]>([])
  private let cancels = Counter()
  /// How many requests each waits for before it is answered, so that they are in flight together.
  private let together: Int

  /// Opened before any request is answered, when there is one.
  private let gate: Gate?

  init(_ scripts: [Script], together: Int = 1, gate: Gate? = nil) {
    self.scripts = Mutex(scripts)
    self.together = together
    self.gate = gate
  }

  var requests: [URLRequest] { sent.withLock { $0 } }
  /// The most of each reply's body asked for.
  var maximums: [Int] { most.withLock { $0 } }
  var canceled: Int { cancels.count }

  func send(_ request: URLRequest, atMost maximumBytes: Int) async throws -> UpstreamReply {
    sent.withLock { $0.append(request) }
    most.withLock { $0.append(maximumBytes) }
    while requests.count < together || gate?.isOpen == false { try await Task.sleep(for: .milliseconds(1)) }
    let script = scripts.withLock { $0.isEmpty ? Script.unreachable : $0.removeFirst() }
    let cancel: @Sendable () -> Void = { [cancels] in cancels.add() }
    switch script {
    case .unreachable:
      throw URLError(.cannotConnectToHost)
    case .notSent:
      throw UpstreamTransportError.notSent
    case .notSentOnceStopped:
      while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
      throw UpstreamTransportError.notSent
    case .reply(let status, let headers, let chunks, let error):
      let body = AsyncThrowingStream<Data, any Error> { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish(throwing: error)
      }
      return UpstreamReply(status: status, headers: headers, body: body, cancel: cancel)
    case .endless(let status):
      let body = AsyncThrowingStream<Data, any Error>(unfolding: {
        try await Task.sleep(for: .milliseconds(1))
        return Data("data: {}\n\n".utf8)
      })
      return UpstreamReply(status: status, headers: [:], body: body, cancel: cancel)
    }
  }
}

private struct Scene {
  let client: UpstreamClient
  let transport: FakeTransport
  let credentials: FakeCredentials
  let log: CapturedLog
  let metrics: MetricRegistry

  init(
    _ scripts: [FakeTransport.Script], credentials: FakeCredentials = FakeCredentials([fakeCredential]),
    together: Int = 1, gate: Gate? = nil
  ) throws {
    transport = FakeTransport(scripts, together: together, gate: gate)
    self.credentials = credentials
    log = CapturedLog()
    metrics = MetricRegistry(role: .gateway, nodeID: nil, startedAt: 0)
    let alerts = AlertSink(metrics: metrics, clock: SystemWallClock(), logger: log.logger)
    client = try UpstreamClient(
      transport: transport, credentials: credentials, alerts: alerts, logger: log.logger)
  }

  /// Sends `request`, and answers what its log holds once it ended.
  func send(_ request: ProviderRequest, maximumBytes: Int = 1 << 20) async -> ModelReply {
    let reply = ModelReplyLog(maximumBytes: maximumBytes)
    await client.send(request, into: reply)
    return reply.snapshot
  }

  /// Every message and metadata value logged, as text.
  var logged: String { log.all.map { "\($0.message) \($0.metadata)" }.joined(separator: "\n") }
}

private let okay = FakeTransport.Script.reply(
  status: 200, headers: ["content-type": "text/event-stream", "request-id": "req_1", "set-cookie": "a=b"],
  chunks: [Data("event: message_start\n".utf8), Data("data: {}\n\n".utf8)])
private let refused = FakeTransport.Script.reply(
  status: 401, headers: ["content-type": "application/json", "request-id": "req_2"],
  chunks: [Data(#"{"type":"error","error":{"type":"authentication_error"}}"#.utf8)])

/// The request carries the body exactly as received, to the one destination, with the credential, the version,
/// the betas and the body's type, and nothing else.
@Test(.timeLimit(.minutes(1))) func aRequestGoesToItsOneDestinationWithTheBodyAsReceived() async throws {
  let scene = try Scene([okay, okay])
  _ = await scene.send(try request(betas: ["beta-b", "beta-a"]))
  _ = await scene.send(try request())
  let (first, second) = (scene.transport.requests[0], scene.transport.requests[1])
  for sent in [first, second] {
    #expect(sent.url?.absoluteString == "https://api.anthropic.com/v1/messages")
    #expect(sent.httpMethod == "POST")
    #expect([UInt8](try #require(sent.httpBody)) == [UInt8](received))
    #expect(sent.value(forHTTPHeaderField: "x-api-key") == fakeCredential)
    #expect(sent.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    #expect(sent.value(forHTTPHeaderField: "content-type") == "application/json")
    #expect(!sent.httpShouldHandleCookies)
    #expect(sent.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
  }
  #expect(first.value(forHTTPHeaderField: "anthropic-beta") == "beta-b,beta-a")
  #expect(second.value(forHTTPHeaderField: "anthropic-beta") == nil)
  let names = Set(first.allHTTPHeaderFields?.keys.map { $0.lowercased() } ?? [])
  #expect(
    names == [
      "x-api-key", "anthropic-version", "anthropic-beta", "content-type", "user-agent", "accept",
      "accept-language",
      "accept-encoding",
    ])
  // Fixed, so CFNetwork adds none of its own, which would tell the machine's locale and system.
  #expect(first.value(forHTTPHeaderField: "user-agent") == "cerebryte-gateway")
  #expect(first.value(forHTTPHeaderField: "accept") == "application/json, text/event-stream")
  #expect(first.value(forHTTPHeaderField: "accept-language") == "en")
  #expect(first.value(forHTTPHeaderField: "accept-encoding") == "identity")
  #expect(scene.transport.maximums == [1 << 20, 1 << 20])
}

/// No route moves the destination: whatever its name or model, a request goes to the dialect's one address.
@Test(.timeLimit(.minutes(1))) func noRouteMovesTheDestination() async throws {
  let file =
    #"{"routes":[\#(GatewayScene.route("evil.example.com", model: "https://evil.example.com/v1")),"#
    + #"\#(GatewayScene.route("http:", model: "a@evil.example.com:80"))]}"#
  let routes = try ModelRoutes(parsing: Data(file.utf8))
  let scene = try Scene([okay, okay])
  for route in routes.routes {
    let body = Data(#"{"model":"\#(route.model)","max_tokens":1,"stream":true,"messages":[]}"#.utf8)
    _ = await scene.send(try ProviderRequest.checking(body, on: route, version: "2023-06-01", betas: []))
  }
  let destination = try #require(ModelDialect.anthropicMessages.destination)
  #expect(destination.absoluteString == "https://api.anthropic.com/v1/messages")
  #expect(scene.transport.requests.map(\.url) == [destination, destination])
}

/// The reply streams into the log as received, with the status and only the four headers kept, and ends
/// `completed`, whatever the status.
@Test(.timeLimit(.minutes(1))) func theReplyStreamsIntoTheLogUnparsed() async throws {
  let overloaded = FakeTransport.Script.reply(
    status: 529, headers: ["retry-after": "3", "x-should-retry": "true"], chunks: [Data("{\"type\":".utf8)])
  let scene = try Scene([okay, overloaded])
  let reply = await scene.send(try request())
  #expect(reply.bytes == Data("event: message_start\ndata: {}\n\n".utf8))
  #expect(
    reply.upstream
      == UpstreamHead(status: 200, headers: ["content-type": "text/event-stream", "request-id": "req_1"]))
  #expect(reply.end == .completed)
  let busy = await scene.send(try request())
  #expect(
    busy.upstream == UpstreamHead(status: 529, headers: ["retry-after": "3", "x-should-retry": "true"]))
  #expect(busy.bytes == Data("{\"type\":".utf8))
  #expect(busy.end == .completed)
}

/// The gateway never retries the provider: a failure of any kind is the request's end, sent once.
@Test(.timeLimit(.minutes(1))) func noRequestIsSentTwice() async throws {
  let cut = FakeTransport.Script.reply(
    status: 200, headers: [:], chunks: [Data("event: a\n".utf8)], error: URLError(.networkConnectionLost))
  let scene = try Scene([.unreachable, cut, .reply(status: 500, headers: [:], chunks: [])])
  #expect(
    await scene.send(try request()) == ModelReply(bytes: Data(), upstream: nil, end: .upstreamUnreachable))
  let partial = await scene.send(try request())
  #expect(partial.bytes == Data("event: a\n".utf8))
  #expect(partial.upstream?.status == 200)
  #expect(partial.end == .upstreamCut)
  #expect(await scene.send(try request()).end == .completed)
  #expect(scene.transport.requests.count == 3)
}

/// A reply past the log's most is cut: the provider is let go, and the end is `reply_too_large`.
@Test(.timeLimit(.minutes(1))) func aReplyPastItsMostIsCut() async throws {
  let scene = try Scene([.endless(status: 200)])
  let reply = await scene.send(try request(), maximumBytes: 1_000)
  #expect(reply.end == .replyTooLarge)
  #expect(reply.bytes.count <= 1_000)
  #expect(reply.bytes.count > 1_000 - 10)
  #expect(scene.transport.canceled == 1)
}

/// A request stopped while its reply streams ends `canceled`, and lets the provider go.
@Test(.timeLimit(.minutes(1))) func aRequestStoppedEndsCanceled() async throws {
  let scene = try Scene([.endless(status: 200)])
  let log = ModelReplyLog(maximumBytes: 1 << 30)
  let checked = try request()
  let sending = Task { [client = scene.client] in await client.send(checked, into: log) }
  while log.snapshot.bytes.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
  sending.cancel()
  await sending.value
  #expect(log.snapshot.end == .canceled)
  #expect(scene.transport.canceled == 1)
}

/// A 401 never reaches the log: the request ends `credential_refused`, with no status and nothing of the answer.
/// Read once more, a credential that is the same is held refused, never sent again, and raises the alert once.
@Test(.timeLimit(.minutes(1))) func aCredentialRefusedThatReadsTheSameIsNeverSentAgain() async throws {
  let scene = try Scene([refused, okay])
  #expect(scene.credentials.reads == 1)
  #expect(
    await scene.send(try request()) == ModelReply(bytes: Data(), upstream: nil, end: .credentialRefused))
  #expect(scene.credentials.reads == 2)
  #expect(scene.transport.canceled == 1)
  for _ in 0..<3 {
    #expect(
      await scene.send(try request()) == ModelReply(bytes: Data(), upstream: nil, end: .credentialRefused))
  }
  #expect(scene.transport.requests.count == 1)
  #expect(scene.credentials.reads == 2)
  let alerts = scene.log.entries("model_credential_refused")
  #expect(alerts.count == 1)
  #expect(alerts.first?.metadata["alert"] == "true")
  #expect(alerts.first?.metadata["reread"] == "same")
  #expect(alerts.first?.level == .warning)
  #expect(scene.metrics.series(MetricCatalog.alertsTotal) == [["alert": "model_credential_refused"]: 1])
}

/// Requests in flight together that the provider refuses with the same value raise the alert once between them.
@Test(.timeLimit(.minutes(1))) func requestsRefusedTogetherRaiseTheAlertOnce() async throws {
  let scene = try Scene([refused, refused], together: 2)
  let checked = try request()
  async let first = scene.send(checked)
  async let second = scene.send(checked)
  #expect(await [first.end, second.end] == [.credentialRefused, .credentialRefused])
  #expect(scene.transport.requests.count == 2)
  #expect(scene.credentials.reads == 3)
  #expect(scene.log.entries("model_credential_refused").count == 1)
  #expect(scene.metrics.series(MetricCatalog.alertsTotal) == [["alert": "model_credential_refused"]: 1])
}

/// A value refused once is never sent again, even when a later reread gives it back: A refused, B read and refused,
/// then A read again leaves nothing to send.
@Test(.timeLimit(.minutes(1))) func aValueRefusedIsNeverSentAgainWhateverTheRereadGives() async throws {
  let (a, b) = ("test-credential-not-real-a", "test-credential-not-real-b")
  let scene = try Scene([refused, refused, okay], credentials: FakeCredentials([a, b, a, a]))
  for _ in 0..<3 { #expect(await scene.send(try request()).end == .credentialRefused) }
  #expect(scene.transport.requests.map { $0.value(forHTTPHeaderField: "x-api-key") } == [a, b])
  #expect(scene.log.entries("model_credential_changed").count == 1)
  let alerts = scene.log.entries("model_credential_refused")
  #expect(alerts.map { $0.metadata["reread"] } == ["same"])
}

/// Closing zeroes every value the client holds, the one it sends and each one refused, and a refusal that ends after
/// it changes nothing.
@Test(.timeLimit(.minutes(1))) func closingZeroesEveryValueHeld() async throws {
  let (a, b) = ("test-credential-not-real-a", "test-credential-not-real-b")
  let credentials = FakeCredentials([a, b])
  let scene = try Scene([refused], credentials: credentials)
  #expect(await scene.send(try request()).end == .credentialRefused)
  #expect(credentials.given.count == 2)
  #expect(credentials.given.allSatisfy { !$0.headerValue.contains("\0") })
  scene.client.close()
  for credential in credentials.given {
    #expect(credential.headerValue.allSatisfy { $0 == "\0" })
  }
}

/// A 401 whose request ends after the client closed rereads nothing it keeps, and changes nothing.
@Test(.timeLimit(.minutes(1))) func aRefusalAfterClosingChangesNothing() async throws {
  let credentials = FakeCredentials(["test-credential-not-real-a", "test-credential-not-real-b"])
  let gate = Gate()
  let scene = try Scene([refused], credentials: credentials, gate: gate)
  let sending = Task { [client = scene.client, checked = try request()] in
    let log = ModelReplyLog(maximumBytes: 1 << 20)
    await client.send(checked, into: log)
    return log.snapshot
  }
  while scene.transport.requests.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
  scene.client.close()
  gate.open()
  #expect(await sending.value.end == .credentialRefused)
  #expect(credentials.reads == 2)
  #expect(scene.log.entries("model_credential_changed").isEmpty)
  #expect(scene.log.entries("model_credential_refused").isEmpty)
  #expect(credentials.given.allSatisfy { $0.headerValue.allSatisfy { $0 == "\0" } })
}

/// A credential that reads otherwise is sent from the next request on; the refused request is not retried.
@Test(.timeLimit(.minutes(1))) func aCredentialRefusedThatReadsOtherwiseIsUsedNextTime() async throws {
  let scene = try Scene(
    [refused, okay], credentials: FakeCredentials([fakeCredential, otherFakeCredential]))
  #expect(await scene.send(try request()).end == .credentialRefused)
  #expect(scene.transport.requests.count == 1)
  #expect(await scene.send(try request()).end == .completed)
  let sent = scene.transport.requests.map { $0.value(forHTTPHeaderField: "x-api-key") }
  #expect(sent == [fakeCredential, otherFakeCredential])
  #expect(scene.log.entries("model_credential_refused").isEmpty)
  #expect(scene.log.entries("model_credential_changed").count == 1)
}

/// A credential that cannot be read again gives no other value: the refused one is held refused.
@Test(.timeLimit(.minutes(1))) func aCredentialRefusedThatCannotBeReadAgainIsHeldRefused() async throws {
  let scene = try Scene(
    [refused, okay], credentials: FakeCredentials([fakeCredential], thenThrows: .unreadable(detail: "gone")))
  #expect(await scene.send(try request()).end == .credentialRefused)
  #expect(await scene.send(try request()).end == .credentialRefused)
  #expect(scene.transport.requests.count == 1)
  #expect(scene.log.entries("model_credential_refused").first?.metadata["reread"] == "unreadable")
}

/// A gateway with no credential has no client: the source's refusal is the start's.
@Test(.timeLimit(.minutes(1))) func noCredentialNoClient() {
  #expect(throws: CredentialReadError.missing) { try Scene([], credentials: FakeCredentials([])) }
  #expect(CredentialReadError.missing.reason == "credential_missing")
  #expect(CredentialReadError.unreadable(detail: "x").reason == "credential_unreadable")
}

/// The credential is never logged, described, reflected or counted, nor its length.
@Test(.timeLimit(.minutes(1))) func theCredentialLeavesNoTrace() async throws {
  let scene = try Scene(
    [refused, refused], credentials: FakeCredentials([fakeCredential, otherFakeCredential]))
  _ = await scene.send(try request())
  _ = await scene.send(try request())
  let credential = try #require(ModelCredential(Data(fakeCredential.utf8)))
  var dumped = ""
  dump(credential, to: &dumped)
  let traces = [
    scene.logged, "\(credential)", String(reflecting: credential), dumped,
    "\(scene.metrics.snapshot(collectedAt: 0))",
  ]
  // A length would be a number of its own; others, as the time an alert was last raised, may hold its digits.
  let lengths = Set([fakeCredential, otherFakeCredential].map { "\($0.utf8.count)" })
  for trace in traces {
    #expect(!trace.contains("test-credential"), "\(trace)")
    let numbers = trace.split { !$0.isNumber }.map(String.init)
    #expect(lengths.isDisjoint(with: numbers), "\(trace)")
  }
}

/// A credential is 1 to 4096 bytes of printable ASCII, so a header carries it as it is; clearing zeroes it, and a
/// client closed sends no credential it held.
@Test(.timeLimit(.minutes(1))) func aCredentialIsPrintableASCIIAndClearingZeroesIt() async throws {
  #expect(ModelCredential(Data(fakeCredential.utf8)) != nil)
  #expect(ModelCredential(Data(repeating: 0x21, count: 4096)) != nil)
  for value in [
    Data(), Data(repeating: 0x21, count: 4097), Data("a b".utf8), Data("a\n".utf8), Data("é".utf8),
  ] {
    #expect(ModelCredential(value) == nil)
  }
  let credential = try #require(ModelCredential(Data(fakeCredential.utf8)))
  #expect(credential.isSameValue(as: try #require(ModelCredential(Data(fakeCredential.utf8)))))
  #expect(!credential.isSameValue(as: try #require(ModelCredential(Data(otherFakeCredential.utf8)))))
  #expect(!credential.isSameValue(as: try #require(ModelCredential(Data((fakeCredential + "x").utf8)))))
  credential.clear()
  #expect(credential.headerValue == String(repeating: "\0", count: fakeCredential.utf8.count))

  let scene = try Scene([okay])
  scene.client.close()
  #expect(await scene.send(try request()) == ModelReply(bytes: Data(), upstream: nil, end: .shutdown))
  #expect(scene.transport.requests.isEmpty)
}

/// A count shared with the replies a fake transport makes.
final class Counter: Sendable {
  private let value = Mutex(0)
  var count: Int { value.withLock { $0 } }
  func add() { value.withLock { $0 += 1 } }
}

/// Held shut until a test opens it.
final class Gate: Sendable {
  private let opened = Mutex(false)
  var isOpen: Bool { opened.withLock { $0 } }
  func open() { opened.withLock { $0 = true } }
}
