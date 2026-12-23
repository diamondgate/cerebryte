import CerebryteAgent
import Foundation
import Synchronization
import Testing

// Every reply here is canned and every credential a generated fake, so no test reaches a network or a real key.

@Test(.timeLimit(.minutes(1))) func loopRunsToolAndSendsResultBack() async throws {
  let transport = RecordingTransport(
    .answer(status: 200, text: thinkingToolUseStream), .answer(status: 200, text: textStream))
  let handler = CountingHandler(.result(.object(["state": .string("done")]), untrusted: []))
  let conversation = try anthropicConversation(transport: transport, read: handler)

  let events = await events(of: conversation.send("status"))

  #expect(handler.inputs == [.object(["job_id": .string("j1")])])
  #expect(events.last == .turnEnded(.completed))
  let sent = transport.sent
  try #require(sent.count == 2)
  let messages = try body(of: sent[1])["messages"]
  #expect(messages?[1] == .object(["role": .string("assistant"), "content": firstAssistantContent]))
  #expect(
    messages?[2]
      == .object([
        "role": .string("user"),
        "content": .array([
          .object([
            "type": .string("tool_result"), "tool_use_id": .string("toolu_1"),
            "content": .string(#"{"state":"done"}"#), "is_error": .bool(false),
          ])
        ]),
      ]))
  // The content goes back as the same bytes, its signature among them.
  #expect(sent[1].body.range(of: try firstAssistantContent.encoded()) != nil)
  #expect(sent[1].body.range(of: Data(#""signature":"\#(signature)""#.utf8)) != nil)
}

@Test(.timeLimit(.minutes(1))) func unauthorizedRefreshesOnce() async throws {
  let (rejected, fresh) = (fakeValue(), fakeValue())
  let source = ScriptedSource(name: "store", before: rejected, after: fresh)
  let transport = RecordingTransport(.answer(status: 401, text: ""), .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error == nil)
  #expect(result.events.last == .stop(.endTurn))
  #expect(source.invalidations == 1)
  #expect(transport.sent.map { $0.headers["authorization"] } == ["Bearer \(rejected)", "Bearer \(fresh)"])
}

/// The rejected value is not sent again, whether its own source gives it back or another one does.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func refreshReturningSameValueIsNotResent(fromAnotherSource: Bool) async throws {
  let rejected = fakeValue()
  let sources: [any CredentialSource] =
    fromAnotherSource
    ? [
      ScriptedSource(name: "store", before: rejected, after: nil),
      ScriptedSource(name: "other", value: rejected),
    ]
    : [ScriptedSource(name: "store", value: rejected)]
  let transport = RecordingTransport(.answer(status: 401, text: ""), .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: sources).stream(quickRequest))

  #expect(result.error as? ProviderError == .unauthorized)
  #expect(transport.sent.count == 1)
}

@Test(.timeLimit(.minutes(1))) func refreshWithNoCredentialLeftThrowsUnauthorized() async throws {
  let source = ScriptedSource(name: "store", before: fakeValue(), after: nil)
  let transport = RecordingTransport(.answer(status: 401, text: ""), .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error as? ProviderError == .unauthorized)
  #expect(transport.sent.count == 1)
}

@Test(.timeLimit(.minutes(1))) func secondUnauthorizedThrows() async throws {
  let source = ScriptedSource(name: "store", before: fakeValue(), after: fakeValue())
  let transport = RecordingTransport(
    .answer(status: 401, text: ""), .answer(status: 401, text: ""), .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error as? ProviderError == .unauthorized)
  #expect(transport.sent.count == 2)
  #expect(source.invalidations == 1)
}

/// A challenge the transport refuses, such as a proxy's 407, is not sent again and reads as a plain
/// `ProviderError`, so the router falls back.
@Test(.timeLimit(.minutes(1))) func refusedChallengeReachesTheRouterAsUnreachable() async throws {
  let transport = RecordingTransport(
    .thrown(FinalProviderError(.unreachable)), .answer(status: 200, text: textStream))
  let anthropic = provider(transport, sources: [ScriptedSource(name: "store", value: fakeValue())])
  let router = try Router(config: .defaults, providers: ["anthropic": anthropic])

  let direct = await read(
    provider(
      RecordingTransport(.thrown(FinalProviderError(.unreachable))),
      sources: [ScriptedSource(name: "store", value: fakeValue())]
    ).stream(quickRequest))
  let routed = await read(router.stream(quickRequest, use: "conversation"))

  #expect(direct.error as? ProviderError == .unreachable)
  #expect(routed.error == nil)
  #expect(routed.events.last == .stop(.endTurn))
  // Not sent again on its own route, then sent on the fallback's.
  #expect(
    try transport.sent.map { try body(of: $0)["model"] }
      == [.string("claude-opus-5-6"), .string("claude-haiku-5-5")])
}

@Test(.timeLimit(.minutes(1))) func requestBodiesNeverContainCredential() async throws {
  let (rejected, fresh) = (fakeValue(), fakeValue())
  let source = ScriptedSource(name: "store", before: rejected, after: fresh)
  let transport = RecordingTransport(
    .answer(status: 401, text: ""), .answer(status: 200, text: thinkingToolUseStream),
    .answer(status: 200, text: textStream))
  let conversation = try anthropicConversation(transport: transport, sources: [source])

  let events = await events(of: conversation.send("status"))

  #expect(events.last == .turnEnded(.completed))
  let sent = transport.sent
  #expect(
    sent.map { $0.headers["authorization"] } == ["Bearer \(rejected)", "Bearer \(fresh)", "Bearer \(fresh)"])
  for request in sent {
    for value in [rejected, fresh] {
      #expect(request.body.range(of: Data(value.utf8)) == nil)
      #expect(!request.headers.contains { $0.key != "authorization" && $0.value.contains(value) })
      #expect(!request.url.absoluteString.contains(value))
    }
  }
}

@Test(.timeLimit(.minutes(1))) func streamWithoutMessageStopEndsAsStreamEnded() async throws {
  let cut = textStream.components(separatedBy: "event: message_stop")[0]
  let transport = RecordingTransport(.answer(status: 200, text: cut))

  let result = await read(
    provider(transport, sources: [ScriptedSource(name: "store", value: fakeValue())]).stream(quickRequest))

  #expect(result.error as? ProviderError == .streamEnded)
  #expect(!result.events.contains { if case .stop = $0 { true } else { false } })
}

@Test(.timeLimit(.minutes(1))) func readerGivingUpCancelsTheRequest() async throws {
  let (released, release) = AsyncStream<Void>.makeStream()
  let (started, start) = AsyncStream<Void>.makeStream()
  let partial = thinkingToolUseStream.components(separatedBy: "event: content_block_stop")[0]
  let transport = RecordingTransport(.stalled(text: partial, released: release))
  let stream = provider(transport, sources: [ScriptedSource(name: "store", value: fakeValue())]).stream(
    quickRequest)
  let reader = Task {
    for try await _ in stream { start.yield() }
  }

  for await _ in started { break }
  reader.cancel()
  // Ends only when the body's reader gives it up.
  for await _ in released {}

  #expect(transport.sent.count == 1)
}

@Test(.timeLimit(.minutes(1))) func cancellingDuringARetryWaitSendsNothingMore() async throws {
  let transport = RecordingTransport(.answer(status: 529, text: ""), .answer(status: 200, text: textStream))
  let clock = ParkedClock()
  let stream = AnthropicProvider(
    credentials: CredentialChain([ScriptedSource(name: "store", value: fakeValue())]), transport: transport,
    sleeper: clock
  ).stream(quickRequest)
  let reader = Task { await read(stream) }

  await clock.parked()
  reader.cancel()
  // Ends only when the wait is cancelled.
  await clock.woken()
  _ = await reader.value

  #expect(transport.sent.count == 1)
}

/// The API may ask for a 401 to be sent again; the refused credential is not.
@Test(.timeLimit(.minutes(1))) func unauthorizedIsNeverRetriedWithTheSameCredential() async throws {
  let (rejected, fresh) = (fakeValue(), fakeValue())
  let source = ScriptedSource(name: "store", before: rejected, after: fresh)
  let retry = ["x-should-retry": "true"]
  let transport = RecordingTransport(
    .answer(status: 401, headers: retry, text: ""), .answer(status: 401, headers: retry, text: ""),
    .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error as? ProviderError == .unauthorized)
  #expect(transport.sent.map { $0.headers["authorization"] } == ["Bearer \(rejected)", "Bearer \(fresh)"])
}

/// A 403 is a refusal of what the credential may do, not of the credential: no source is told to forget it.
@Test(.timeLimit(.minutes(1))) func forbiddenNeitherRefreshesNorInvalidates() async throws {
  let source = ScriptedSource(name: "store", before: fakeValue(), after: fakeValue())
  let transport = RecordingTransport(
    .answer(status: 403, headers: ["x-should-retry": "true"], text: ""),
    .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error as? ProviderError == .unauthorized)
  #expect(transport.sent.count == 1)
  #expect(source.invalidations == 0)
}

/// A transport's refused 401 challenge, as `URLSessionModelTransport` reports it, counts as a 401.
@Test(.timeLimit(.minutes(1))) func refusedUnauthorizedChallengeRefreshesOnce() async throws {
  let (rejected, fresh) = (fakeValue(), fakeValue())
  let source = ScriptedSource(name: "store", before: rejected, after: fresh)
  let transport = RecordingTransport(
    .thrown(FinalProviderError(.unauthorized, status: 401)), .answer(status: 200, text: textStream))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error == nil)
  #expect(source.invalidations == 1)
  #expect(transport.sent.map { $0.headers["authorization"] } == ["Bearer \(rejected)", "Bearer \(fresh)"])
}

enum AfterRefresh: CaseIterable, Sendable {
  case overloaded, unauthorizedAgain, failedStream, noCredential, sameValue, brokenSource
}

/// Once a request has refreshed its credential, whatever then fails before the reply begins reads as
/// `.unauthorized`, so the router tries no other route, which would refresh a second time.
@Test(.timeLimit(.minutes(1)), arguments: AfterRefresh.allCases)
func failureAfterARefreshDoesNotFallBack(after: AfterRefresh) async throws {
  let (rejected, fresh) = (fakeValue(), fakeValue())
  let source =
    switch after {
    case .overloaded, .unauthorizedAgain, .failedStream:
      ScriptedSource(name: "store", before: rejected, after: fresh)
    case .noCredential: ScriptedSource(name: "store", before: rejected, after: nil)
    case .sameValue: ScriptedSource(name: "store", value: rejected)
    case .brokenSource: ScriptedSource(name: "store", before: rejected, after: nil, breaks: true)
    }
  let resent: Reply =
    switch after {
    case .overloaded: .answer(status: 529, text: "")
    case .unauthorizedAgain: .answer(status: 401, text: "")
    case .failedStream:
      .answer(
        status: 200,
        text: "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}\n\n")
    case .noCredential, .sameValue, .brokenSource: .answer(status: 200, text: textStream)
    }
  let transport = RecordingTransport(
    .answer(status: 401, text: ""), resent, .answer(status: 200, text: textStream),
    .answer(status: 200, text: textStream))
  var once = RetryPolicy()
  once.attempts = 1
  let anthropic = AnthropicProvider(
    credentials: CredentialChain([source]), transport: transport, retry: once)
  let router = try Router(config: .defaults, providers: ["anthropic": anthropic])

  let result = await read(router.stream(quickRequest, use: "conversation"))

  #expect(result.error as? ProviderError == .unauthorized)
  #expect(source.invalidations == 1)
  #expect(transport.sent.filter { $0.headers["authorization"] == "Bearer \(rejected)" }.count == 1)
  #expect(try transport.sent.allSatisfy { try body(of: $0)["model"] == .string("claude-opus-5-6") })
}

/// Once the reply has begun, the router cannot try another route, so a failure keeps its own reason.
@Test(.timeLimit(.minutes(1))) func failureAfterARefreshedReplyBeganKeepsItsReason() async throws {
  let source = ScriptedSource(name: "store", before: fakeValue(), after: fakeValue())
  let cut = textStream.components(separatedBy: "event: message_stop")[0]
  let transport = RecordingTransport(.answer(status: 401, text: ""), .answer(status: 200, text: cut))

  let result = await read(provider(transport, sources: [source]).stream(quickRequest))

  #expect(result.error as? ProviderError == .streamEnded)
  #expect(result.events.contains(.textDelta("Hello")))
}

@Test(.timeLimit(.minutes(1))) func providerIsNamedAnthropic() {
  #expect(provider(RecordingTransport(), sources: []).id == "anthropic")
}

// MARK: - Helpers

private let signature = "EqQBCkgIARABGAIiQL+/sig/with+plus=="

/// A response that thinks, signed, and then asks for `getJob`.
private let thinkingToolUseStream = #"""
  event: message_start
  data: {"type":"message_start","message":{"id":"msg_1","role":"assistant","content":[],"usage":{"input_tokens":40,"output_tokens":1}}}

  event: content_block_start
  data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Look up j1."}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"\#(signature)"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":0}

  event: content_block_start
  data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"getJob","input":{}}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"job_id\": \"j1\"}"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":1}

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":30}}

  event: message_stop
  data: {"type":"message_stop"}

  """#

/// What `thinkingToolUseStream` must be sent back as.
private let firstAssistantContent = JSONValue.array([
  .object(["type": .string("thinking"), "thinking": .string("Look up j1."), "signature": .string(signature)]),
  .object([
    "type": .string("tool_use"), "id": .string("toolu_1"), "name": .string("getJob"),
    "input": .object(["job_id": .string("j1")]),
  ]),
])

private let quickRequest = ModelRequest(
  system: "system", messages: [ModelMessage(role: .operator_, parts: [.text("hi")])], tools: [],
  route: Route(name: "quick", provider: "anthropic", model: "claude-haiku-5-5", effort: "low"))

private func fakeValue() -> String { "fake-\(UUID().uuidString)" }

private func provider(_ transport: RecordingTransport, sources: [any CredentialSource]) -> AnthropicProvider {
  AnthropicProvider(credentials: CredentialChain(sources), transport: transport)
}

/// A conversation on the default routes, with `getJob` as its one tool.
private func anthropicConversation(
  transport: RecordingTransport, read: CountingHandler = CountingHandler(),
  sources: [any CredentialSource] = [ScriptedSource(name: "store", value: fakeValue())]
) throws -> Conversation {
  let router = try Router(config: .defaults, providers: ["anthropic": provider(transport, sources: sources)])
  return try Conversation(
    system: "system", tools: [tool("getJob", .read, read)], router: router,
    permissions: PermissionEngine(rules: []), approver: RecordingApprover(.decline))
}

private func body(of request: HTTPRequestParts) throws -> JSONValue {
  try JSONDecoder().decode(JSONValue.self, from: request.body)
}

/// The events of `stream`, and the error that ended it, if any.
private func read(
  _ stream: AsyncThrowingStream<ModelEvent, any Error>
) async -> (events: [ModelEvent], error: (any Error)?) {
  var events: [ModelEvent] = []
  do {
    for try await event in stream { events.append(event) }
    return (events, nil)
  } catch {
    return (events, error)
  }
}

private func lines(of text: String) -> [String] {
  text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
}

private enum Reply: Sendable {
  case answer(status: Int, headers: [String: String] = [:], text: String)
  case thrown(any Error)
  /// A successful response whose body sends `text` and then nothing, until its reader gives it up, which
  /// finishes `released`.
  case stalled(text: String, released: AsyncStream<Void>.Continuation)
}

/// Gives each send the next canned reply, and keeps every request it was sent.
private final class RecordingTransport: ModelTransport {
  private let state: Mutex<(replies: [Reply], sent: [HTTPRequestParts])>

  init(_ replies: Reply...) {
    state = Mutex((replies, []))
  }

  var sent: [HTTPRequestParts] { state.withLock { $0.sent } }

  func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse {
    let reply = state.withLock { state in
      state.sent.append(request)
      return state.replies.isEmpty ? nil : state.replies.removeFirst()
    }
    switch reply {
    case .answer(let status, let headers, let text):
      return HTTPStreamResponse(
        status: status, headers: headers,
        lines: AsyncThrowingStream { continuation in
          for line in lines(of: text) { continuation.yield(line) }
          continuation.finish()
        })
    case .thrown(let error):
      throw error
    case .stalled(let text, let released):
      return HTTPStreamResponse(
        status: 200, headers: [:],
        lines: AsyncThrowingStream { continuation in
          for line in lines(of: text) { continuation.yield(line) }
          // Keeps the continuation alive, or the body would end.
          continuation.onTermination = { _ in
            _ = continuation
            released.finish()
          }
        })
    case nil:
      Issue.record("sent more often than replies were canned")
      throw ProviderError.unreachable
    }
  }
}

/// Gives `before` until it is told to forget it, and `after` from then on, or throws then if it `breaks`; values
/// become API keys.
private final class ScriptedSource: CredentialSource {
  let name: String
  private let before: String
  private let after: String?
  private let breaks: Bool
  private let forgotten = Mutex(0)

  init(name: String, before: String, after: String?, breaks: Bool = false) {
    self.name = name
    self.before = before
    self.after = after
    self.breaks = breaks
  }

  /// Gives `value` whether or not it was told to forget it.
  convenience init(name: String, value: String) {
    self.init(name: name, before: value, after: value)
  }

  var invalidations: Int { forgotten.withLock { $0 } }

  func credential(for provider: String) async throws -> Credential? {
    if breaks, invalidations > 0 { throw CocoaError(.fileReadNoPermission) }
    guard let value = invalidations == 0 ? before : after else { return nil }
    return try Credential(kind: .apiKey(value), source: name)
  }

  func invalidate(for provider: String) async {
    forgotten.withLock { $0 += 1 }
  }
}

/// A clock whose sleep says that it began, then lasts until its task is cancelled, and says so.
private final class ParkedClock: Clock {
  typealias Instant = ContinuousClock.Instant

  private let entered = AsyncStream<Void>.makeStream()
  private let left = AsyncStream<Void>.makeStream()

  var now: Instant { ContinuousClock.now }
  var minimumResolution: Duration { .zero }

  func parked() async {
    for await _ in entered.stream { return }
  }

  func woken() async {
    for await _ in left.stream { return }
  }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    entered.continuation.yield()
    let wake = AsyncStream<Void>.makeStream()
    await withTaskCancellationHandler {
      for await _ in wake.stream {}
    } onCancel: {
      wake.continuation.finish()
    }
    left.continuation.yield()
    throw CancellationError()
  }
}

extension JSONValue {
  /// The element at `index` of an array; nil when there is none or the value is not an array.
  fileprivate subscript(index: Int) -> JSONValue? {
    guard case .array(let elements) = self, elements.indices.contains(index) else { return nil }
    return elements[index]
  }
}
