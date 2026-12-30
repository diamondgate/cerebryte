import Foundation
import Synchronization
import Testing

@testable import CerebryteAgent

// Every reply here is canned, so no test reaches a network. Status codes, error bodies and the retry rules are
// those of https://platform.claude.com/docs/en/api/errors (retrieved 2026-12-21).

@Test(.timeLimit(.minutes(1))) func retriesOverloadedThenSucceeds() async throws {
  let transport = FakeTransport(
    .answer(status: 529, lines: [errorJSON("overloaded_error", "Overloaded")]),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.events == textEvents)
  #expect(result.error == nil)
  #expect(transport.sendCount == 2)
  #expect(clock.slept == [.seconds(1)])
}

@Test(.timeLimit(.minutes(1))) func honorsRetryAfter() async throws {
  let transport = FakeTransport(
    .answer(status: 429, headers: ["retry-after": "7"], lines: []),
    .answer(status: 529, headers: ["retry-after": "120"], lines: []),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.error as? ProviderError == .overloaded)
  #expect(transport.sendCount == 2)
  #expect(clock.slept == [.seconds(7)])
}

@Test(.timeLimit(.minutes(1)), arguments: ["30.001", "120", "1e300", "inf", "+infinity"])
func retryAfterBeyondMaximumGivesUp(header: String) async throws {
  let transport = FakeTransport(
    .answer(status: 429, headers: ["retry-after": header], lines: []),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.error as? ProviderError == .rateLimited)
  #expect(transport.sendCount == 1)
  #expect(clock.slept.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func retryAfterOfExactlyTheMaximumIsWaited() async throws {
  let transport = FakeTransport(
    .answer(status: 429, headers: ["retry-after": "30"], lines: []),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.events == textEvents)
  #expect(clock.slept == [.seconds(30)])
}

@Test(.timeLimit(.minutes(1))) func backsOffWithoutRetryAfter() async throws {
  let transport = FakeTransport(
    .answer(status: 503, lines: []), .answer(status: 503, lines: []),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.events == textEvents)
  #expect(clock.slept == [.seconds(1), .seconds(2)])
}

@Test(.timeLimit(.minutes(1))) func doesNotRetryBadRequest() async throws {
  let transport = FakeTransport(
    .answer(status: 400, lines: [errorJSON("invalid_request_error", "max_tokens: too large")]),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.error as? ProviderError == .badRequest("max_tokens: too large"))
  #expect(transport.sendCount == 1)
  #expect(clock.slept.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func givesUpAfterAttempts() async throws {
  let transport = FakeTransport(
    .answer(status: 529, lines: []), .answer(status: 529, lines: []), .answer(status: 529, lines: []),
    .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  let result = await read(from: transport, clock: clock)

  #expect(result.error as? ProviderError == .overloaded)
  #expect(transport.sendCount == 3)
  #expect(clock.slept.count == 2)
}

@Test(.timeLimit(.minutes(1))) func connectionFailureIsRetried() async throws {
  let transport = FakeTransport(.unreachable, .answer(status: 200, lines: lines(of: textStream)))

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.events == textEvents)
  #expect(transport.sendCount == 2)
}

@Test(.timeLimit(.minutes(1))) func otherSendErrorsAreNotRetried() async throws {
  let refused = ProviderError.badRequest("the request URL is not https")
  let transport = FakeTransport(.thrown(refused), .answer(status: 200, lines: lines(of: textStream)))

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.error as? ProviderError == refused)
  #expect(transport.sendCount == 1)
}

@Test(.timeLimit(.minutes(1))) func finalTransportErrorIsNotRetried() async throws {
  let transport = FakeTransport(
    .thrown(FinalProviderError(.unreachable)), .answer(status: 200, lines: lines(of: textStream)))

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.error as? ProviderError == .unreachable)
  #expect(transport.sendCount == 1)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [ProviderError.outcomeUnknown as any Error, FinalProviderError(.outcomeUnknown)])
func aRequestThatMayHaveStartedIsNotSentAgain(thrown: any Error) async throws {
  let transport = FakeTransport(.thrown(thrown), .answer(status: 200, lines: lines(of: textStream)))

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.error as? ProviderError == .outcomeUnknown)
  #expect(transport.sendCount == 1)
}

private let retryCases: [(status: Int, headers: [String: String], body: String, retried: Bool)] = [
  (408, [:], "", true), (409, [:], "", true), (429, [:], "", true), (500, [:], "", true),
  (501, [:], "", true), (503, [:], "", true), (504, [:], "", true), (529, [:], "", true),
  (400, [:], "", false), (401, [:], "", false), (402, [:], "", false), (403, [:], "", false),
  (404, [:], "", false), (413, [:], "", false), (307, [:], "", false),
  (500, ["x-should-retry": "false"], "", false), (529, ["x-should-retry": "FALSE"], "", false),
  (400, ["x-should-retry": "true"], "", true),
  // A refused credential fails again however often it is sent.
  (401, ["x-should-retry": "true"], "", false), (403, ["x-should-retry": "true"], "", false),
  (429, [:], spendCapBody, false),
]

@Test(.timeLimit(.minutes(1)), arguments: retryCases)
func retriesOnlyWhatTheDocsCallRetryable(
  status: Int, headers: [String: String], body: String, retried: Bool
) async throws {
  let transport = FakeTransport(
    .answer(status: status, headers: headers, lines: [body]),
    .answer(status: 200, lines: lines(of: textStream)))

  _ = await read(from: transport, clock: RecordingClock())

  #expect(transport.sendCount == (retried ? 2 : 1))
}

/// Only a 401 says that another credential may be tried; a 403 is a refusal of what this one may do.
@Test(.timeLimit(.minutes(1))) func only401IsARefusedCredential() async throws {
  let refused = await read(from: FakeTransport(.answer(status: 401, lines: [])), clock: RecordingClock())
  let forbidden = await read(from: FakeTransport(.answer(status: 403, lines: [])), clock: RecordingClock())
  let challenged = await read(
    from: FakeTransport(.thrown(FinalProviderError(.unauthorized, status: 401))), clock: RecordingClock())

  #expect(refused.error is CredentialRefused)
  #expect(forbidden.error as? ProviderError == .unauthorized)
  #expect(challenged.error is CredentialRefused)
}

/// A 401 that arrives as the request is canceled is still reported, so its credential can be recorded as
/// refused; any other answer to a canceled request ends it as canceled.
@Test(.timeLimit(.minutes(1)), arguments: [(401, true), (529, false), (200, false)])
func refusalIsReportedToACanceledRequest(status: Int, isRefusal: Bool) async {
  let transport = FakeTransport(
    .answer(status: status, lines: []), onSend: { withUnsafeCurrentTask { $0?.cancel() } })

  let result = await Task {
    try await steady.response(to: request, over: transport, sleeper: RecordingClock())
  }
  .result

  let error = #expect(throws: (any Error).self) { try result.get() }
  #expect(isRefusal ? error is CredentialRefused : error is CancellationError)
  #expect(transport.sendCount == 1)
}

/// A credential refused meanwhile, as when another request had it refused, is not sent again however the
/// failure it waited after may be retried.
@Test(.timeLimit(.minutes(1))) func credentialRefusedMeanwhileIsNotSentAgain() async {
  let transport = FakeTransport(
    .answer(status: 529, lines: []), .answer(status: 200, lines: lines(of: textStream)))
  let clock = RecordingClock()

  await #expect(throws: CredentialRefused.self) {
    try await steady.response(to: request, over: transport, sleeper: clock) { transport.sendCount > 0 }
  }
  #expect(transport.sendCount == 1)
  #expect(clock.slept.count == 1)
}

@Test(.timeLimit(.minutes(1))) func endWithoutMessageStopThrowsStreamEnded() async throws {
  let cut = textStream.components(separatedBy: "event: message_stop")[0]
  let transport = FakeTransport(
    .answer(status: 200, lines: lines(of: cut)), .answer(status: 200, lines: lines(of: textStream)))

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.events == Array(textEvents.prefix(4)))
  #expect(result.error as? ProviderError == .streamEnded)
  #expect(transport.sendCount == 1)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (Dropped() as any Error, ProviderError.streamEnded),
    (ProviderError.malformedStream("invalid UTF-8"), .badRequest("malformed stream: invalid UTF-8")),
  ])
func failureAfterALineIsNeverRetried(failure: any Error, expected: ProviderError) async throws {
  // Up to and including the blank line that ends the "Hello" delta.
  let firstLines = Array(lines(of: textStream).prefix(12))
  let transport = FakeTransport(
    .answer(status: 200, lines: firstLines, then: failure), .answer(status: 200, lines: lines(of: textStream))
  )

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.events == Array(textEvents.prefix(2)))
  #expect(result.error as? ProviderError == expected)
  #expect(transport.sendCount == 1)
}

@Test(.timeLimit(.minutes(1))) func cancelingStopsARetrySleep() async throws {
  let transport = FakeTransport(
    .answer(status: 529, lines: []), .answer(status: 200, lines: lines(of: textStream)))
  let clock = SuspendingClock()
  let task = Task { try await steady.response(to: request, over: transport, sleeper: clock) }

  await clock.waitUntilEntered()
  task.cancel()
  let result = await task.result

  #expect(throws: CancellationError.self) { try result.get() }
  #expect(transport.sendCount == 1)
  #expect(clock.wasEntered)
}

@Test(.timeLimit(.minutes(1))) func cancelingTheReadIsNotAStreamEnd() async throws {
  let silent = HTTPStreamResponse(status: 200, headers: [:], lines: AsyncThrowingStream { _ in })
  let task = Task { try await silent.readEvents { _ in } }
  task.cancel()

  let result = await task.result

  #expect(throws: CancellationError.self) { try result.get() }
}

@Test(.timeLimit(.minutes(1))) func errorBodyIsReadToAtMost64KiB() async throws {
  // 1023 bytes and a line feed: 64 of these lines are exactly 64 KiB.
  let line = String(repeating: " ", count: 1023)
  let pulls = Counter()
  let endless = AsyncThrowingStream<String, any Error> { pulls.next() <= 100 ? line : nil }

  let body = await HTTPStreamResponse(status: 400, headers: [:], lines: endless).errorBody()

  #expect(body == "")
  #expect(pulls.value == 65)

  let fitting = await HTTPStreamResponse(
    status: 400, headers: [:], lines: stream(of: Array(repeating: line, count: 64))
  ).errorBody()
  #expect(fitting.utf8.count == 64 * 1024 - 1)
}

@Test(.timeLimit(.minutes(1))) func errorBodyOverSeveralLinesIsOneBody() async throws {
  let transport = FakeTransport(
    .answer(
      status: 404,
      lines: [
        "{", #"  "type": "error","#, #"  "error": {"type": "not_found_error", "message": "Not found"}"#, "}",
      ]))

  let result = await read(from: transport, clock: RecordingClock())

  #expect(result.error as? ProviderError == .badRequest("Not found"))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (401, "", ProviderError.unauthorized), (403, "", .unauthorized), (407, "", .unreachable),
    (429, "", .rateLimited),
    (529, "", .overloaded), (500, errorJSON("overloaded_error", "Overloaded"), .overloaded),
    (500, errorJSON("api_error", "Internal"), .unreachable), (502, "", .unreachable), (503, "", .unreachable),
    (504, errorJSON("timeout_error", "Timed out"), .unreachable), (501, "", .unreachable),
    (400, errorJSON("invalid_request_error", "max_tokens: too large"), .badRequest("max_tokens: too large")),
    (402, errorJSON("billing_error", "Billing"), .badRequest("Billing")),
    (404, errorJSON("not_found_error", "Not found"), .badRequest("Not found")),
    (408, "", .badRequest("HTTP status 408")),
    (409, errorJSON("conflict_error", "Conflict"), .badRequest("Conflict")),
    (413, "<html>Request Entity Too Large</html>", .badRequest("HTTP status 413")),
    (
      400, #"{"type":"error","error":{"type":"x","message":"a","message":"b"}}"#,
      .badRequest("HTTP status 400")
    ),
    (400, #"{"type":"error","error":{"type":"x","message":7}}"#, .badRequest("HTTP status 400")),
    (400, #"{"type":"error","error":{"type":"x","message":""}}"#, .badRequest("HTTP status 400")),
    (307, "", .unreachable), (101, "", .unreachable), (600, "", .unreachable),
  ])
func classifyTable(status: Int, body: String, expected: ProviderError) {
  #expect(classify(status: status, body: body) == expected)
}

@Test(.timeLimit(.minutes(1)), arguments: [200, 201, 204, 299])
func classifyPassesSuccess(status: Int) {
  #expect(classify(status: status, body: errorJSON("api_error", "ignored")) == nil)
}

@Test(.timeLimit(.minutes(1))) func errorMessageIsBounded() {
  let long = String(repeating: "\u{e9}", count: 600)

  #expect(classify(status: 400, body: errorJSON("x", long)) == .badRequest(String(long.prefix(500))))
}

@Test(.timeLimit(.minutes(1))) func retryPolicyDefaults() {
  let policy = RetryPolicy()

  #expect(policy.attempts == 3)
  #expect(policy.baseDelay == .seconds(1))
  #expect(policy.maximumDelay == .seconds(30))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("7", Duration.seconds(7)), ("0", .zero), ("1.5", .milliseconds(1500)), ("30", .seconds(30)),
    ("-1", .seconds(4)), ("inf", .seconds(4)), ("nan", .seconds(4)),
    ("", .seconds(4)),
    ("Wed, 21 Oct 2015 07:28:00 GMT", .seconds(4)),
  ])
func retryAfterInSecondsWins(header: String, delay: Duration) {
  #expect(steady.delay(attempt: 3, retryAfter: header) == delay)
}

@Test(.timeLimit(.minutes(1))) func retryAfterBeyondMaximumIsCutWithoutTrapping() {
  #expect(steady.delay(attempt: 1, retryAfter: "1e300") == steady.maximumDelay)
  #expect(steady.delay(attempt: 1, retryAfter: "120") == steady.maximumDelay)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [(-1, 1), (0, 1), (1, 1), (2, 2), (3, 4), (5, 16), (6, 30), (1000, 30), (Int.max, 30)])
func backoffDoublesUpToTheMaximum(attempt: Int, seconds: Int) {
  #expect(steady.delay(attempt: attempt, retryAfter: nil) == .seconds(seconds))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (0.5, Duration.milliseconds(3500)), (1, .seconds(3)), (7, .seconds(4)), (-1, .seconds(4)),
    (.nan, .seconds(4)),
  ])
func jitterTakesUpToAQuarterOff(random: Double, delay: Duration) {
  var policy = RetryPolicy()
  policy.jitter = { random }

  #expect(policy.delay(attempt: 3, retryAfter: nil) == delay)
  #expect(policy.delay(attempt: 3, retryAfter: "7") == .seconds(7))
}

// MARK: - Lines

@Test(.timeLimit(.minutes(1))) func splitterEndsALineOnEachTerminator() throws {
  #expect(try split("a\nb\r\nc\rd\n\ne\r\rf\n\rg") == ["a", "b", "c", "d", "", "e", "", "f", "", "g"])
}

@Test(.timeLimit(.minutes(1))) func carriageReturnAndLineFeedAcrossChunksAreOneTerminator() throws {
  var splitter = LineSplitter()

  #expect(try take("a\r", into: &splitter) == ["a"])
  #expect(try take("\n", into: &splitter) == [])
  #expect(try take("\nb\n", into: &splitter) == ["", "b"])
  #expect(try splitter.finish() == nil)
}

@Test(.timeLimit(.minutes(1))) func splitterStripsOneLeadingByteOrderMark() throws {
  let mark: [UInt8] = [0xEF, 0xBB, 0xBF]

  #expect(try split(mark + Array("a\n".utf8) + mark + Array("b\n".utf8)) == ["a", "\u{FEFF}b"])
  #expect(try split(mark + mark + Array("a\n".utf8)) == ["\u{FEFF}a"])
  #expect(try split(Array("x\n".utf8) + mark + Array("y".utf8)) == ["x", "\u{FEFF}y"])
  #expect(try split(mark + Array("\n\n".utf8)) == ["", ""])
  #expect(try split(mark) == [])
}

@Test(.timeLimit(.minutes(1))) func splitterKeepsTheLastUnterminatedLine() throws {
  #expect(try split("a\nb") == ["a", "b"])
  #expect(try split("a\r") == ["a"])
  #expect(try split("") == [])
}

@Test(.timeLimit(.minutes(1))) func splitterBoundsALineWhileReading() throws {
  #expect(LineSplitter().maxLineBytes == ServerSentEventParser.maxBytes)
  var splitter = LineSplitter(maxLineBytes: 4)

  #expect(try take("abcd\nabcd", into: &splitter) == ["abcd"])
  #expect(throws: ProviderError.malformedStream("line too long")) { try splitter.take(UInt8(ascii: "e")) }
  // The terminator does not count towards the line.
  var other = LineSplitter(maxLineBytes: 4)
  #expect(try take("abcd\r\n", into: &other) == ["abcd"])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    [0xFF, 0x0A], [0xC0, 0xAF, 0x0A], [0xED, 0xA0, 0x80, 0x0A], [0x61, 0xE2, 0x82], [0xEF, 0xBB],
  ] as [[UInt8]])
func splitterRefusesInvalidUTF8(bytes: [UInt8]) {
  #expect(throws: ProviderError.malformedStream("invalid UTF-8")) { try split(bytes) }
}

@Test(.timeLimit(.minutes(1))) func splitLinesFeedTheParser() throws {
  var parser = ServerSentEventParser()
  let events = try split("\u{FEFF}event: a\r\ndata: one\r\rdata: two\n\n").compactMap { try parser.feed($0) }

  #expect(
    events == [ServerSentEvent(event: "a", data: "one"), ServerSentEvent(event: "message", data: "two")])
}

// MARK: - URLSession

#if os(macOS)
  @Test(.timeLimit(.minutes(1))) func urlSessionTransportRefusesPlainHTTP() async throws {
    let url = try #require(URL(string: "http://refused.invalid/v1/messages"))
    let transport = URLSessionModelTransport(protocolClasses: [StubProtocol.self])

    await #expect(throws: ProviderError.badRequest("the request URL is not https")) {
      try await transport.send(HTTPRequestParts(url: url, headers: request.headers, body: Data()))
    }
    #expect(StubProtocol.requests(to: "refused.invalid").isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func urlSessionKeepsNothingAndAllowsLongSilences() {
    let configuration = URLSessionModelTransport().configuration

    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.httpShouldSetCookies == false)
    #expect(configuration.urlCache == nil)
    #expect(configuration.urlCredentialStorage == nil)
    #expect(configuration.timeoutIntervalForRequest == 300)
  }

  @Test(.timeLimit(.minutes(1))) func urlSessionTransportStreamsLinesAsSent() async throws {
    let transport = URLSessionModelTransport(protocolClasses: [StubProtocol.self])

    let response = try await transport.send(try stubRequest(to: "stream.invalid"))
    var received: [String] = []
    for try await line in response.lines { received.append(line) }

    #expect(response.status == 200)
    #expect(response.headers["retry-after"] == "3")
    #expect(received == ["event: a", "data: x", "", "data: y"])
    let sent = try #require(StubProtocol.requests(to: "stream.invalid").first)
    #expect(sent.httpMethod == "POST")
    #expect(sent.value(forHTTPHeaderField: "authorization") == "Bearer test-key")
  }

  @Test(.timeLimit(.minutes(1))) func urlSessionTransportRefusesRedirects() async throws {
    let transport = URLSessionModelTransport(protocolClasses: [StubProtocol.self])

    let response = try await transport.send(try stubRequest(to: "redirect.invalid"))

    #expect(response.status == 307)
    #expect(StubProtocol.requests(to: "elsewhere.invalid").isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func cancelingTheLinesStopsTheURLSessionTask() async throws {
    let transport = URLSessionModelTransport(protocolClasses: [StubProtocol.self])
    let response = try await transport.send(try stubRequest(to: "hang.invalid"))

    let reader = Task { for try await _ in response.lines {} }
    reader.cancel()

    await StubProtocol.waitUntilStopped("hang.invalid")
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (NSURLAuthenticationMethodServerTrust, true), (NSURLAuthenticationMethodHTTPBasic, false),
      (NSURLAuthenticationMethodHTTPDigest, false), (NSURLAuthenticationMethodHTMLForm, false),
      (NSURLAuthenticationMethodNTLM, false), (NSURLAuthenticationMethodNegotiate, false),
      (NSURLAuthenticationMethodClientCertificate, false), ("SomethingNew", false),
    ])
  func sessionCancelsEveryChallengeButServerTrust(method: String, isHandled: Bool) async throws {
    // The task is never resumed, so nothing is sent.
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: AnthropicRequest.endpoint)
    let record = ChallengeRecord()
    task.delegate = record
    let space = URLProtectionSpace(
      host: "api.anthropic.com", port: 443, protocol: NSURLProtectionSpaceHTTPS, realm: nil,
      authenticationMethod: method)
    let offered = URLCredential(user: "throwaway", password: "throwaway", persistence: .none)
    let asked = HTTPURLResponse(
      url: AnthropicRequest.endpoint, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)
    let challenge = URLAuthenticationChallenge(
      protectionSpace: space, proposedCredential: offered, previousFailureCount: 0, failureResponse: asked,
      error: nil, sender: RecordingSender(host: "api.anthropic.com"))

    let (disposition, credential) = await RequestGuard().urlSession(
      session, task: task, didReceive: challenge)

    #expect(disposition == (isHandled ? .performDefaultHandling : .cancelAuthenticationChallenge))
    #expect(credential == nil)
    #expect(record.refused == (isHandled ? nil : ChallengeRecord.Refusal(status: 401)))
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ("basic401.invalid", nil), ("proxy407.invalid", ProviderError.unreachable),
      ("certificate.invalid", .unreachable),
    ])
  func canceledChallengeEndsTheRequestWithItsStatus(host: String, expected: ProviderError?) async throws {
    let transport = URLSessionModelTransport(protocolClasses: [StubProtocol.self])
    let clock = RecordingClock()

    let error = await #expect(throws: (any Error).self) {
      try await steady.response(to: try stubRequest(to: host), over: transport, sleeper: clock)
    }
    // A 401 challenge is a refused credential, which a provider may replace once.
    if let expected {
      #expect(error as? ProviderError == expected)
    } else {
      #expect(error is CredentialRefused)
    }
    // Sent once in all, though the policy allows three.
    #expect(StubProtocol.requests(to: host).count == 1)
    #expect(clock.slept.isEmpty)
    // What this shows of a cancel is only what a URL protocol sees: the session called none of the sender's
    // answers, a credential included, and failed the load. It cannot show what the system's own HTTP loader
    // would have sent.
    #expect(RecordingSender.answers(to: host).isEmpty)
  }

  /// A refused 401 challenge is a refused credential, whether or not the caller canceled meanwhile; any other
  /// failure of a canceled caller is its cancel.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (401, false, "refused"), (401, true, "refused"), (407, false, "final"), (407, true, "canceled"),
      (nil, false, "final"), (nil, true, "canceled"),
    ] as [(Int?, Bool, String)])
  func failedLoadEndsWith(challenge status: Int?, canceled: Bool, expected: String) {
    let withChallenge = URLSessionModelTransport.loadFailure(
      refused: ChallengeRecord.Refusal(status: status), isCanceled: canceled)
    let without = URLSessionModelTransport.loadFailure(refused: nil, isCanceled: canceled)

    switch expected {
    case "refused":
      #expect(withChallenge as? FinalProviderError == FinalProviderError(.unauthorized, status: 401))
    case "final": #expect(withChallenge as? FinalProviderError == FinalProviderError(.unreachable))
    default: #expect(withChallenge is CancellationError)
    }
    if canceled {
      #expect(without is CancellationError)
    } else {
      #expect(without as? ProviderError == .unreachable)
    }
  }

  @Test(.timeLimit(.minutes(1))) func sessionCancelOfAnUncanceledCallerIsUnreachable() async throws {
    let transport = URLSessionModelTransport(protocolClasses: [StubProtocol.self])

    await #expect(throws: ProviderError.unreachable) {
      try await transport.send(try stubRequest(to: "canceled.invalid"))
    }
  }

  private func stubRequest(to host: String) throws -> HTTPRequestParts {
    let url = try #require(URL(string: "https://\(host)/v1/messages"))
    return HTTPRequestParts(url: url, headers: request.headers, body: Data("{}".utf8))
  }

  /// Records, by host, each answer the session gives to a challenge that it sent.
  final class RecordingSender: NSObject, URLAuthenticationChallengeSender, Sendable {
    private static let recorded = Mutex<[String: [String]]>([:])

    static func answers(to host: String) -> [String] { recorded.withLock { $0[host] ?? [] } }

    private let host: String

    init(host: String) {
      self.host = host
    }

    private func record(_ answer: String) { Self.recorded.withLock { $0[host, default: []].append(answer) } }

    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { record("credential") }

    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { record("without") }

    func cancel(_ challenge: URLAuthenticationChallenge) { record("cancel") }

    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { record("default") }

    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { record("reject") }
  }

  /// Answers by host, without a network, and records each request it is given.
  final class StubProtocol: URLProtocol {
    private static let seen = Mutex<[String: [URLRequest]]>([:])
    private static let stops = AsyncStream<String>.makeStream()

    static func requests(to host: String) -> [URLRequest] { seen.withLock { $0[host] ?? [] } }

    static func waitUntilStopped(_ host: String) async {
      for await stopped in stops.stream where stopped == host { return }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let host = request.url?.host() ?? ""
      Self.seen.withLock { $0[host, default: []].append(request) }
      switch host {
      case "stream.invalid":
        let mark = Data([0xEF, 0xBB, 0xBF])
        respond(
          headers: ["Content-Type": "text/event-stream", "Retry-After": "3"],
          chunks: [mark + Data("event: a\r".utf8), Data("\ndata: x\r\n\r\n".utf8), Data("data: y".utf8)],
          finishing: true)
      case "redirect.invalid":
        redirect(to: "https://elsewhere.invalid/v1/messages")
      case "basic401.invalid":
        challenge(
          URLProtectionSpace(
            host: host, port: 443, protocol: NSURLProtectionSpaceHTTPS, realm: "api",
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic),
          status: 401, header: "WWW-Authenticate")
      case "proxy407.invalid":
        challenge(
          URLProtectionSpace(
            proxyHost: "proxy.invalid", port: 8080, type: NSURLProtectionSpaceHTTPSProxy, realm: "proxy",
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic),
          status: 407, header: "Proxy-Authenticate")
      case "certificate.invalid":
        challenge(
          URLProtectionSpace(
            host: host, port: 443, protocol: NSURLProtectionSpaceHTTPS, realm: nil,
            authenticationMethod: NSURLAuthenticationMethodClientCertificate),
          status: nil, header: nil)
      case "canceled.invalid":
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
      case "hang.invalid":
        respond(
          headers: ["Content-Type": "text/event-stream"], chunks: [Data("data: x\n\n".utf8)], finishing: false
        )
      default:
        client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
      }
    }

    override func stopLoading() { Self.stops.continuation.yield(request.url?.host() ?? "") }

    private func respond(headers: [String: String], chunks: [Data], finishing: Bool) {
      guard let url = request.url,
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
      else { return }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
      if finishing { client?.urlProtocolDidFinishLoading(self) }
    }

    /// Asks for a credential, as the response with `status` would, or as a TLS handshake does when it is nil.
    /// A cancel is the only answer under test, and the session ends the load for it.
    private func challenge(_ space: URLProtectionSpace, status: Int?, header: String?) {
      let asked = request.url.flatMap { url in
        status.flatMap { status in
          HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: header.map { [$0: #"Basic realm="api""#] })
        }
      }
      let challenge = URLAuthenticationChallenge(
        protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: asked,
        error: nil, sender: RecordingSender(host: request.url?.host() ?? ""))
      client?.urlProtocol(self, didReceive: challenge)
    }

    private func redirect(to target: String) {
      guard let url = request.url, let next = URL(string: target),
        let response = HTTPURLResponse(
          url: url, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target])
      else { return }
      var redirected = request
      redirected.url = next
      client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    }
  }
#endif

// MARK: - Helpers

private let request = HTTPRequestParts(
  url: AnthropicRequest.endpoint, headers: ["authorization": "Bearer test-key"], body: Data("{}".utf8))

/// A policy whose delays have no jitter.
private let steady: RetryPolicy = {
  var policy = RetryPolicy()
  policy.jitter = { 0 }
  return policy
}()

/// What `textStream` assembles into.
private let textEvents: [ModelEvent] = [
  .usage(Usage(input: 25, output: 1, cacheRead: 7, cacheWrite: 3)),
  .textDelta("Hello"),
  .textDelta("!"),
  .usage(Usage(input: 0, output: 14, cacheRead: 0, cacheWrite: 0)),
  .assistantContent(
    provider: "anthropic", .array([.object(["type": .string("text"), "text": .string("Hello!")])])),
  .stop(.endTurn),
]

private let spendCapBody = #"""
  {"type":"error","error":{"type":"rate_limit_error","message":"You have reached your API usage limits: ...","details":{"error_code":"enforced_spend_limit_reached"}}}
  """#

private struct Dropped: Error {}

private func errorJSON(_ type: String, _ message: String) -> String {
  #"{"type":"error","error":{"type":"\#(type)","message":"\#(message)"},"request_id":"req_1"}"#
}

private func lines(of text: String) -> [String] {
  text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
}

private func stream(of lines: [String], then failure: (any Error)? = nil) -> AsyncThrowingStream<
  String, any Error
> {
  AsyncThrowingStream { continuation in
    for line in lines { continuation.yield(line) }
    continuation.finish(throwing: failure)
  }
}

/// The events of the response that `transport` ends up giving, and the error that ended them, if any.
private func read(
  from transport: FakeTransport, clock: RecordingClock
) async -> (events: [ModelEvent], error: (any Error)?) {
  var events: [ModelEvent] = []
  do {
    let response = try await steady.response(to: request, over: transport, sleeper: clock)
    try await response.readEvents { events.append($0) }
    return (events, nil)
  } catch {
    return (events, error)
  }
}

private func split(_ text: String) throws -> [String] { try split(Array(text.utf8)) }

private func split(_ bytes: [UInt8]) throws -> [String] {
  var splitter = LineSplitter()
  var lines = try bytes.compactMap { try splitter.take($0) }
  if let last = try splitter.finish() { lines.append(last) }
  return lines
}

private func take(_ text: String, into splitter: inout LineSplitter) throws -> [String] {
  try text.utf8.compactMap { try splitter.take($0) }
}

private enum Reply: Sendable {
  case answer(status: Int, headers: [String: String] = [:], lines: [String], then: (any Error)? = nil)
  case unreachable
  case thrown(any Error)
}

/// Gives each send the next canned reply, and counts the sends.
private final class FakeTransport: ModelTransport {
  private let replies: Mutex<[Reply]>
  private let sends = Mutex(0)
  private let onSend: @Sendable () -> Void

  init(_ replies: Reply..., onSend: @escaping @Sendable () -> Void = {}) {
    self.replies = Mutex(replies)
    self.onSend = onSend
  }

  var sendCount: Int { sends.withLock { $0 } }

  func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse {
    sends.withLock { $0 += 1 }
    onSend()
    let reply = replies.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    switch reply {
    case .answer(let status, let headers, let lines, let failure):
      return HTTPStreamResponse(status: status, headers: headers, lines: stream(of: lines, then: failure))
    case .unreachable: throw ProviderError.unreachable
    case .thrown(let error): throw error
    case nil:
      Issue.record("sent more often than replies were canned")
      throw ProviderError.unreachable
    }
  }
}

/// A clock whose sleeps end at once, after recording how long they were for.
private final class RecordingClock: Clock {
  struct Instant: InstantProtocol {
    var offset: Duration

    func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    func duration(to other: Instant) -> Duration { other.offset - offset }
    static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  private let state = Mutex((now: Instant(offset: .zero), slept: [Duration]()))

  var now: Instant { state.withLock { $0.now } }
  var minimumResolution: Duration { .zero }
  var slept: [Duration] { state.withLock { $0.slept } }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    try Task.checkCancellation()
    state.withLock { state in
      state.slept.append(state.now.duration(to: deadline))
      state.now = deadline
    }
  }
}

/// A clock whose sleep says that it began, then lasts until its task is canceled.
private final class SuspendingClock: Clock {
  typealias Instant = RecordingClock.Instant

  private let entered = AsyncStream<Void>.makeStream()
  private let entries = Mutex(0)

  var now: Instant { Instant(offset: .zero) }
  var minimumResolution: Duration { .zero }
  var wasEntered: Bool { entries.withLock { $0 } > 0 }

  func waitUntilEntered() async {
    for await _ in entered.stream { return }
  }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    entries.withLock { $0 += 1 }
    entered.continuation.yield()
    let wake = AsyncStream<Void>.makeStream()
    await withTaskCancellationHandler {
      for await _ in wake.stream {}
    } onCancel: {
      wake.continuation.finish()
    }
    throw CancellationError()
  }
}

private final class Counter: Sendable {
  private let count = Mutex(0)

  var value: Int { count.withLock { $0 } }

  func next() -> Int {
    count.withLock {
      $0 += 1; return $0
    }
  }
}
