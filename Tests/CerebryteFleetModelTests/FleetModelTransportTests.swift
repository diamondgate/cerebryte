import CerebryteAgent
import CerebryteFleetModel
import CerebryteGatewayAPI
import CerebryteProtocol
import Foundation
import Testing

// Every gateway here is a script and every credential a generated fake, so no test reaches a network or a real key.

private let reply = Array(
  """
  event: message_start
  data: {"type":"message_start","message":{"content":[]}}

  event: content_block_start
  data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"h\u{E9}llo \u{1F600}"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":0}

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

  event: message_stop
  data: {"type":"message_stop"}


  """.utf8)

private let replyLines = String(decoding: reply, as: UTF8.self).split(
  separator: "\n", omittingEmptySubsequences: false
)
.dropLast().map(String.init)

/// Two bytes into the reply's one character of four.
private let insideACharacter = (reply.firstIndex(of: 0xF0) ?? 0) + 2

private let completed = Components.Schemas.ModelRequestEnd(state: "completed", length: Int64(reply.count))

// MARK: Reading

@Test(.timeLimit(.minutes(1))) func aWholeReplyInOneReadIsTheProvidersResponse() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()
  let request = providerRequest()

  let response = try await transport(gateway, signer).send(request)
  let read = await collect(response)

  #expect(response.status == 200)
  #expect(response.headers == ["content-type": "text/event-stream"])
  #expect(read.lines == replyLines)
  #expect(read.error == nil)
  let start = try #require(gateway.calls("startModelRequest").first)
  let parsed = try ModelStart(parsing: start.body)
  #expect(parsed.body == request.body)
  #expect(signer.signed.map(\.route) == ["quick"])
  #expect(gateway.calls("readModelStream").map { $0.query("offset") } == [["0"]])
  #expect(gateway.calls("readModelStream").map { $0.query("wait") } == [["15"]])
  #expect(gateway.calls("cancelModelRequest").isEmpty)
  #expect(!gateway.overlapped)
}

/// Cut inside a line, and inside a character of four bytes.
@Test(.timeLimit(.minutes(1)), arguments: [20, insideACharacter])
func aReplySplitAcrossReadsIsJoinedWhole(cut: Int) async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)),
    .stream(streamAnswer(reply[cut...], at: cut, end: completed)))

  let read = await collect(try await transport(gateway).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(read.error == nil)
  #expect(gateway.calls("readModelStream").map { $0.query("offset") } == [["0"], ["\(cut)"]])
}

@Test(.timeLimit(.minutes(1))) func anEmptyAnswerIsReadAgain() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(.init(offset: 0, bytes: [])),
    .stream(streamAnswer(reply, at: 0, end: completed)))

  let read = await collect(try await transport(gateway).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(read.error == nil)
  #expect(gateway.calls("readModelStream").map { $0.query("offset") } == [["0"], ["0"]])
}

/// The end names more bytes than were read, or does not know how many there were.
@Test(.timeLimit(.minutes(1)), arguments: [Int64(reply.count + 10), nil])
func aCutReplyEndsItsLinesEarly(length: Int64?) async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply, at: 0, end: .init(state: "shutdown", length: length))))

  let read = await collect(try await transport(gateway).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(read.error as? ProviderError == .streamEnded)
  // Its end was read, so there is nothing to cancel.
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aReadSessionThatFailsIsOpenedAgainAtItsOffset() async throws {
  let cut = 37
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)), .fail,
    .stream(streamAnswer(reply[cut...], at: cut, end: completed)))

  let read = await collect(try await transport(gateway).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(read.error == nil)
  let reads = gateway.calls("readModelStream")
  #expect(reads.map { $0.query("offset") } == [["0"], ["\(cut)"], ["\(cut)"]])
  #expect(reads[1].session == reads[0].session)
  #expect(reads[2].session != reads[1].session)
}

/// The control session is open 1 and the read session open 2, so the reopens are opens 3 to 5.
@Test(.timeLimit(.minutes(1)), arguments: [(Set([3, 4]), false), (Set([3, 4, 5]), true)])
func aReadGivesUpAfterThreeFailedReopens(failing: Set<Int>, givesUp: Bool) async throws {
  let cut = 37
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)), .fail,
    .stream(streamAnswer(reply[cut...], at: cut, end: completed)))
  gateway.failOpens(failing)
  let clock = RecordingClock()

  let response = try await transport(gateway, FakeSigner(), clock).send(providerRequest())
  let read = await collect(response)
  try await waitFor { !givesUp || !gateway.calls("cancelModelRequest").isEmpty }

  #expect(response.status == 200)
  #expect(clock.slept == [.seconds(1), .seconds(2), .seconds(4)])
  if givesUp {
    #expect(read.error as? ProviderError == .outcomeUnknown)
    #expect(gateway.opens == 5)
    // It stopped short of the end, so the request is let go of.
    #expect(gateway.calls("cancelModelRequest").map(\.session) == [1])
  } else {
    #expect(read.error == nil)
    #expect(read.lines == replyLines)
  }
}

@Test(.timeLimit(.minutes(1))) func aReadThatFailsTwiceGoesOnAtItsOffsetAfterItsWaits() async throws {
  let cut = 37
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)), .fail,
    .stream(streamAnswer(reply[cut...], at: cut, end: completed)))
  gateway.failOpens([3])
  let clock = RecordingClock()

  let read = await collect(try await transport(gateway, FakeSigner(), clock).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(read.error == nil)
  #expect(clock.slept == [.seconds(1), .seconds(2)])
  #expect(clock.now.offset == .seconds(3))
  #expect(gateway.opens == 4)
  #expect(gateway.calls("readModelStream").map { $0.query("offset") } == [["0"], ["\(cut)"], ["\(cut)"]])
  #expect(gateway.calls("readModelStream").last?.session == 4)
}

@Test(.timeLimit(.minutes(1))) func fourFailedReadsGiveUpAfterSevenSeconds() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply[..<37], at: 0)), .fail)
  gateway.failOpens([3, 4, 5])
  let clock = RecordingClock()

  let read = await collect(try await transport(gateway, FakeSigner(), clock).send(providerRequest()))

  #expect(read.error as? ProviderError == .outcomeUnknown)
  #expect(clock.now.offset == .seconds(7))
  #expect(gateway.opens == 5)
}

/// The cancel goes out while the read waits to open its session again, and ends that wait: none is opened.
@Test(.timeLimit(.minutes(1))) func cancelingDuringABackoffCancelsOnceAtOnce() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply[..<37], at: 0)), .fail)
  let clock = HoldingClock()
  let response = try await transport(gateway, FakeSigner(), clock).send(providerRequest())
  let reader = Task { await collect(response) }
  try await waitFor { clock.sleeps == 1 }

  reader.cancel()
  _ = await reader.value
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }
  try await Task.sleep(for: .milliseconds(50))

  #expect(gateway.calls("cancelModelRequest").map(\.session) == [1])
  #expect(gateway.opens == 2)
  #expect(gateway.calls("readModelStream").count == 2)
  #expect(clock.sleeps == 1)
}

/// The session's own request budget, and a gateway that may answer soon: the same offset is read again after a wait.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (429, "rate_limited"), (503, "session_unavailable"), (503, "roster_stale"), (503, "clock_unconfirmed"),
  ])
func aReadRefusedForNowIsReadAgainAtItsOffset(status: Int, reason: String) async throws {
  let cut = 20
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)), .problem(status, .init(reason: reason)),
    .problem(status, .init(reason: reason)), .stream(streamAnswer(reply[cut...], at: cut)),
    .problem(status, .init(reason: reason)),
    .stream(.init(offset: Int64(reply.count), bytes: [], end: completed)))
  let clock = RecordingClock()

  let read = await collect(try await transport(gateway, FakeSigner(), clock).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(read.error == nil)
  // An answered read starts the waits over.
  #expect(clock.slept == [.seconds(1), .seconds(2), .seconds(1)])
  #expect(
    gateway.calls("readModelStream").map { $0.query("offset") }
      == [["0"], ["\(cut)"], ["\(cut)"], ["\(cut)"], ["\(reply.count)"], ["\(reply.count)"]])
  #expect(Set(gateway.calls("readModelStream").map(\.session)) == [2])
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aReadRefusedOtherwiseGivesTheReplyUp() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<20], at: 0)), .problem(404, .init(reason: "not_found")))
  let clock = RecordingClock()

  let read = await collect(try await transport(gateway, FakeSigner(), clock).send(providerRequest()))
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(read.error as? FinalProviderError == FinalProviderError(.badRequest("not_found")))
  #expect(clock.slept.isEmpty)
  #expect(gateway.calls("cancelModelRequest").count == 1)
}

/// A read's wait and every wait of the backoff after it stay under the gateway's 30 s abandon time, so a reply is
/// never abandoned while its reads fail.
@Test(.timeLimit(.minutes(1))) func aReadAndItsBackoffStayUnderTheAbandonTime() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply[..<37], at: 0)), .fail)
  gateway.failOpens([3, 4, 5])
  let clock = RecordingClock()

  _ = await collect(try await transport(gateway, FakeSigner(), clock).send(providerRequest()))

  let waits = gateway.calls("readModelStream").flatMap { $0.query("wait") }.compactMap(Int64.init)
  #expect(waits == [15, 15])
  #expect(.seconds(waits.max() ?? 0) + clock.slept.reduce(.zero, +) < .seconds(30))
}

/// The request was started, so one whose reply is given up before its head may have started: no route sends it
/// again.
@Test(.timeLimit(.minutes(1))) func aReadThatGivesUpBeforeTheHeadLeavesTheOutcomeUnknown() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .fail)
  gateway.failOpens([3, 4, 5])

  await #expect(throws: ProviderError.outcomeUnknown) {
    try await transport(gateway).send(providerRequest())
  }
}

/// The cancel goes through the control session while the read still holds its own, so it does not wait behind it.
@Test(.timeLimit(.minutes(1))) func cancelingTheReaderCancelsOnceWhileAReadWaits() async throws {
  let cut = 37
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)),
    .holdUntilCanceled(streamAnswer([], at: cut, end: .init(state: "canceled", length: Int64(cut)))))
  let response = try await transport(gateway).send(providerRequest())
  let reader = Task { await collect(response) }
  try await waitFor { gateway.calls("readModelStream").count == 2 }

  reader.cancel()
  let read = await reader.value
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  // Its lines end where it was canceled, with a cancel or with no more, as a stream does.
  #expect(read.lines.count < replyLines.count)
  #expect(read.error == nil || read.error is CancellationError)
  let cancels = gateway.calls("cancelModelRequest")
  #expect(cancels.map(\.session) == [1])
  #expect(cancels.first?.path == "/model/requests/\(RequestID.r1)/cancel")
  #expect(gateway.calls("readModelStream").last?.session != 1)
  #expect(!gateway.overlapped)
}

/// A stream asked for a line in a task already canceled does not ask the reply for it.
@Test(.timeLimit(.minutes(1))) func cancelingBetweenLinesCancelsTheRequest() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<37], at: 0)),
    .holdUntilCanceled(streamAnswer([], at: 37, end: .init(state: "canceled", length: 37))))
  let response = try await transport(gateway).send(providerRequest())

  let reader = Task {
    var lines = response.lines.makeAsyncIterator()
    _ = try await lines.next()
    withUnsafeCurrentTask { $0?.cancel() }
    return try await lines.next()
  }
  _ = try? await reader.value
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(gateway.calls("cancelModelRequest").map(\.session) == [1])
}

/// The provider's message ended, so its lines are let go of; the reply is still read to its end, which frees its
/// place at the gateway, and is not canceled, which would count it at its reservation.
@Test(.timeLimit(.minutes(1))) func linesLetGoOfBeforeTheEndAreReadToItWithNoCancel() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply, at: 0)),
    .stream(.init(offset: Int64(reply.count), bytes: [], end: completed)))
  let response = try await transport(gateway).send(providerRequest())

  var read: [String] = []
  for try await line in response.lines {
    read.append(line)
    if read.count == replyLines.count { break }
  }
  try await waitFor { gateway.calls("readModelStream").count == 2 }
  try await Task.sleep(for: .milliseconds(50))

  #expect(read == replyLines)
  #expect(gateway.calls("readModelStream").last?.query("offset") == ["\(reply.count)"])
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

/// Lines kept for a reader that does not take them are bounded: past the bound they end, and the reply is still read
/// to its end, with no cancel.
@Test(.timeLimit(.minutes(1))) func linesNotTakenAreBoundedAndTheReplyIsStillReadToItsEnd() async throws {
  let line = "data: " + String(repeating: "x", count: 1_000)
  let long = Array(String(repeating: line + "\n", count: 1_500).utf8)
  let chunk = 1 << 18
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  for start in stride(from: 0, to: long.count, by: chunk) {
    let end = min(start + chunk, long.count)
    let last =
      end == long.count ? Components.Schemas.ModelRequestEnd(state: "completed", length: Int64(end)) : nil
    gateway.script("readModelStream", .stream(streamAnswer(long[start..<end], at: start, end: last)))
  }
  let response = try await transport(gateway).send(providerRequest())
  try await waitFor { gateway.calls("readModelStream").count == (long.count + chunk - 1) / chunk }
  try await Task.sleep(for: .milliseconds(50))

  let read = await collect(response)

  #expect(read.error as? ProviderError == .streamEnded)
  #expect(!read.lines.isEmpty && read.lines.count < 1_500)
  #expect(read.lines.reduce(0) { $0 + $1.utf8.count + 1 } <= 1 << 20)
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

@Test(.timeLimit(.minutes(1))) func cancelingTheSendCancelsTheRequest() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .holdUntilCanceled(.init(offset: 0, bytes: [], end: .init(state: "canceled"))))
  let fleet = transport(gateway)
  let sending = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("readModelStream").count == 1 }

  sending.cancel()

  await #expect(throws: CancellationError.self) { try await sending.value }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }
  #expect(gateway.calls("cancelModelRequest").count == 1)
}

// MARK: Refusals

@Test(.timeLimit(.minutes(1))) func anExhaustedQuotaNamesItsBudgetAndReset() async throws {
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest",
    .problem(429, .init(reason: "quota_exceeded", budget: "device_day", resets_at: 1_798_761_600)))

  await #expect(
    throws: FinalProviderError(
      .budgetExhausted(budget: "device_day", resetsAt: Date(timeIntervalSince1970: 1_798_761_600)))
  ) {
    try await transport(gateway).send(providerRequest())
  }
  #expect(gateway.calls("startModelRequest").count == 1)
}

/// A refusal says nothing was carried out, so the same bytes go again: one signature for the send.
@Test(.timeLimit(.minutes(1))) func aRateLimitedStartIsSentAgainAsTheSameBytes() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .problem(429, .init(reason: "rate_limited")), .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  let read = await collect(try await transport(gateway, signer, clock).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(clock.slept == [.seconds(2)])
  let starts = gateway.calls("startModelRequest")
  #expect(starts.count == 2)
  #expect(starts.first?.body == starts.last?.body)
  #expect(signer.signed.count == 1)
}

@Test(.timeLimit(.minutes(1))) func aSecondRateLimitEndsTheRequest() async throws {
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest", .problem(429, .init(reason: "rate_limited")),
    .problem(429, .init(reason: "rate_limited")))
  let clock = RecordingClock()

  await #expect(throws: FinalProviderError(.rateLimited)) {
    try await transport(gateway, FakeSigner(), clock).send(providerRequest())
  }
  #expect(gateway.calls("startModelRequest").count == 2)
  #expect(clock.slept == [.seconds(2)])
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (403, Components.Schemas.Problem(reason: "credential_refused"), ProviderError.unauthorized),
    (403, .init(reason: "presence_required"), .badRequest("presence_required")),
    (
      400, .init(reason: "invalid_body", detail: "invalid_member thinking"),
      .badRequest("invalid_body invalid_member")
    ),
  ])
func aRefusedStartEndsTheRequest(status: Int, problem: Components.Schemas.Problem, error: ProviderError)
  async throws
{
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .problem(status, problem))

  await #expect(throws: FinalProviderError(error)) {
    try await transport(gateway).send(providerRequest())
  }
  #expect(gateway.calls("startModelRequest").count == 1)
}

@Test(.timeLimit(.minutes(1))) func aStaleRosterIsUnreachable() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .problem(503, .init(reason: "roster_stale")))

  await #expect(throws: ProviderError.unreachable) {
    try await transport(gateway).send(providerRequest())
  }
}

/// A refused credential is never a 401, which would ask the provider to replace a credential it does not hold.
@Test(.timeLimit(.minutes(1))) func aCredentialTheProviderRefusedIsUnauthorized() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(.init(offset: 0, bytes: [], end: .init(state: "credential_refused"))))

  await #expect(throws: FinalProviderError(.unauthorized, status: nil)) {
    try await transport(gateway).send(providerRequest())
  }
}

@Test(.timeLimit(.minutes(1))) func anUnknownRouteIsListedAgainOnce() async throws {
  let gateway = FakeGateway()
  let unknown = GatewayAnswer.problem(400, .init(reason: "invalid_body", detail: "unknown_route quick"))
  gateway.script("startModelRequest", unknown, .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let fleet = transport(gateway)

  let read = await collect(try await fleet.send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(gateway.calls("listModelRoutes").count == 2)
  #expect(gateway.calls("startModelRequest").count == 2)

  gateway.script("startModelRequest", unknown, unknown)
  await #expect(throws: FinalProviderError(.badRequest("invalid_body unknown_route"))) {
    try await fleet.send(providerRequest())
  }
  #expect(gateway.calls("listModelRoutes").count == 3)
  #expect(gateway.calls("startModelRequest").count == 4)
}

// MARK: Signing once

/// A start whose answer was lost may have been carried out, so the same bytes go again, never a new signature, on a
/// control session opened again (lifted from the review's first probe).
@Test(.timeLimit(.minutes(1))) func aStartWhoseAnswerWasLostIsSentAgainAsTheSameBytes() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .fail, .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, clock) = (FakeSigner(), RecordingClock())
  let provider = AnthropicProvider(transport: transport(gateway, signer, clock), sleeper: RecordingClock())

  var events: [ModelEvent] = []
  for try await event in provider.stream(turnRequest) { events.append(event) }

  #expect(events.last == .stop(.endTurn))
  let starts = gateway.calls("startModelRequest")
  #expect(starts.count == 2)
  #expect(starts.first?.body == starts.last?.body)
  #expect(starts.map(\.session) == [1, 2])
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1)])
}

/// Once a start may have been carried out, no failure lets the provider start it again as a new one: its outcome is
/// unknown, and the same bytes go again in the background to learn its id and cancel it.
@Test(.timeLimit(.minutes(1))) func aStartThatMayHaveBeenCarriedOutEndsWithItsOutcomeUnknown() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .fail, .started(RequestID.r1))
  gateway.failOpens([2, 3, 4])
  let (signer, clock) = (FakeSigner(), RecordingClock())
  let provider = AnthropicProvider(transport: transport(gateway, signer, clock), sleeper: RecordingClock())

  await #expect(throws: ProviderError.outcomeUnknown) {
    for try await _ in provider.stream(turnRequest) {}
  }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(gateway.calls("startModelRequest").count == 2)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
  #expect(gateway.calls("readModelStream").isEmpty)
}

/// A turn whose start may have been carried out is not started on the fallback's route, where it would be charged
/// again (lifted from the review's seventh probe).
@Test(.timeLimit(.minutes(1))) func aStartGivenUpIsNotStartedOnAnotherRoute() async throws {
  var large = quickRoute
  large.name = "large"
  large.model = "claude-other-5-5"
  let gateway = FakeGateway(routes: [quickRoute, large])
  gateway.script("startModelRequest", .fail, .fail, .fail, .fail, .started(RequestID.r2))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()
  let provider = AnthropicProvider(transport: transport(gateway, signer), sleeper: RecordingClock())
  let config = RoutingConfig(
    routes: [
      "first": Route(
        name: "first", provider: "anthropic", model: "claude-haiku-5-5", effort: "low", fallback: "second"),
      "second": Route(name: "second", provider: "anthropic", model: "claude-other-5-5", effort: "low"),
    ],
    use: ["conversation": "first"])
  let router = try Router(config: config, providers: ["anthropic": provider])

  await #expect(throws: ProviderError.outcomeUnknown) {
    for try await _ in router.stream(turnRequest, use: "conversation") {}
  }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(signer.signed.map(\.route) == ["quick"])
  #expect(gateway.calls("startModelRequest").count == 5)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r2)/cancel"])
  #expect(gateway.calls("readModelStream").isEmpty)
}

/// A 202 says that the start was carried out, so one whose id does not decode leaves its outcome unknown: the same
/// bytes go again, to be answered with the id.
@Test(.timeLimit(.minutes(1))) func aStartAnsweredWithoutAnIDIsSentAgain() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .startedWithoutAnID, .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  let read = await collect(try await transport(gateway, signer, clock).send(providerRequest()))

  #expect(read.lines == replyLines)
  let starts = gateway.calls("startModelRequest")
  #expect(starts.count == 2)
  #expect(Set(starts.map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1)])
}

/// The gateway names a request by a lowercase UUID, so a 202 with any other id is taken as one without an id: the
/// same bytes go again, no read or cancel goes to the id it gave, and the request is read by the id that follows.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "r1", "", "00000000-0000-4000-8000-00000000000A", "{00000000-0000-4000-8000-000000000001}",
    "00000000000040008000000000000001", "00000000-0000-4000-8000-000000000001/cancel",
  ])
func aStartAnsweredWithAnIDThatIsNoLowercaseUUIDIsSentAgain(id: String) async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(id), .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  let read = await collect(try await transport(gateway, signer, clock).send(providerRequest()))

  #expect(read.lines == replyLines)
  let starts = gateway.calls("startModelRequest")
  #expect(starts.count == 2)
  #expect(Set(starts.map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1)])
  #expect(
    gateway.calls("readModelStream").allSatisfy { $0.path.hasPrefix("/model/requests/\(RequestID.r1)/") })
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

/// One given up leaves its outcome unknown, and is not started on another route.
@Test(.timeLimit(.minutes(1))) func aStartNeverAnsweredWithAnIDEndsWithItsOutcomeUnknown() async throws {
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest", .startedWithoutAnID, .startedWithoutAnID, .startedWithoutAnID, .startedWithoutAnID,
    .started(RequestID.r1))
  let signer = FakeSigner()

  await #expect(throws: ProviderError.outcomeUnknown) {
    try await transport(gateway, signer).send(providerRequest())
  }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(signer.signed.count == 1)
  #expect(gateway.calls("startModelRequest").count == 5)
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
}

/// A refusal made before the gateway looks for a repeat says nothing of an earlier copy, so it ends the request,
/// and the same bytes go again in the background to learn the earlier copy's id and cancel it.
@Test(.timeLimit(.minutes(1))) func aRefusalAfterALostAnswerIsFinal() async throws {
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest", .fail, .problem(403, .init(reason: "presence_required")), .started(RequestID.r1))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  await #expect(throws: ProviderError.outcomeUnknown) {
    try await transport(gateway, signer, clock).send(providerRequest())
  }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(gateway.calls("startModelRequest").count == 3)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1), .seconds(1)])
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
}

/// The gateway's request budget and a 503 may pass soon: the same bytes go again after the waits.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(429, "rate_limited"), (503, "roster_stale")])
func aLostAnswerRefusedForNowIsSentAgain(status: Int, reason: String) async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .fail, .problem(status, .init(reason: reason)), .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  _ = await collect(try await transport(gateway, signer, clock).send(providerRequest()))

  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(gateway.calls("startModelRequest").count == 3)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1), .seconds(2)])
}

/// A refusal made once the gateway looked for a repeat says no copy was carried out, so the start may be signed
/// again, here on the routes listed again.
@Test(.timeLimit(.minutes(1))) func aSettlingRefusalAfterALostAnswerMaySignAgain() async throws {
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest", .fail,
    .problem(400, .init(reason: "invalid_body", detail: "max_tokens_out_of_range")),
    .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()

  _ = await collect(try await transport(gateway, signer).send(providerRequest()))

  #expect(signer.signed.count == 2)
  #expect(gateway.calls("listModelRoutes").count == 2)
}

/// No copy goes once the start's object would have expired.
@Test(.timeLimit(.minutes(1))) func noStartIsSentAgainPastItsLifetime() async throws {
  let clock = RecordingClock()
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest", .advancing(clock, .milliseconds(112_500), .fail), .fail, .fail,
    .started(RequestID.r1))
  let signer = FakeSigner()

  await #expect(throws: ProviderError.outcomeUnknown) {
    try await transport(gateway, signer, clock).send(providerRequest())
  }
  try await waitFor { gateway.calls("startModelRequest").count == 3 }
  try await Task.sleep(for: .milliseconds(50))

  // Sent at 0 s and again at 113.5 s, with 6.5 s left; the send's next would go at 115.5 s, with 4.5 s left, under
  // the 5 s margin. The cancel's own first resend goes at 114.5 s, with 5.5 s left; its next would go at 116.5 s.
  #expect(gateway.calls("startModelRequest").count == 3)
  #expect(clock.slept == [.seconds(1), .seconds(1)])
  #expect(signer.signed.count == 1)
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

/// A start that waited for its turn until its object was nearly expired is never handed over.
@Test(.timeLimit(.minutes(1))) func aStartNearItsExpiryWhenItsTurnComesIsNeverSent() async throws {
  let (gate, clock) = (Gate(), RecordingClock())
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .gated(gate, .advancing(clock, .seconds(116), .started(RequestID.r1))))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()
  let fleet = transport(gateway, signer, clock)
  _ = try? await fleet.send(noRouteRequest)
  let first = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 1 }
  let second = Task { try await fleet.send(providerRequest()) }
  try await waitFor { signer.signed.count == 2 }
  try await Task.sleep(for: .milliseconds(50))

  gate.open()

  _ = await collect(try await first.value)
  await #expect(throws: ProviderError.unreachable) { try await second.value }
  #expect(gateway.calls("startModelRequest").count == 1)
}

/// Reads that fail before the head leave one start and one reservation: the provider does not start it again
/// (lifted from the review's fourth probe).
@Test(.timeLimit(.minutes(1))) func readsThatFailBeforeTheHeadLeaveOneStart() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1), .started(RequestID.r2))
  gateway.script(
    "readModelStream", .fail, .fail, .fail, .fail, .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()
  let provider = AnthropicProvider(transport: transport(gateway, signer), sleeper: RecordingClock())

  await #expect(throws: ProviderError.outcomeUnknown) {
    for try await _ in provider.stream(turnRequest) {}
  }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(gateway.calls("startModelRequest").count == 1)
  #expect(signer.signed.count == 1)
  #expect(gateway.calls("cancelModelRequest").count == 1)
}

@Test(.timeLimit(.minutes(1))) func overCapacitySendsTheSameBytesAgain() async throws {
  let full = GatewayAnswer.problem(409, .init(reason: "over_capacity"))
  let gateway = FakeGateway()
  gateway.script("startModelRequest", full, full, .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  let read = await collect(try await transport(gateway, signer, clock).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(gateway.calls("startModelRequest").count == 3)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1), .seconds(2)])
}

/// An over_capacity says nothing of a copy still being checked, so after a lost answer it is no proof that none
/// committed: the same bytes go again, and running out of waits leaves the outcome unknown, not overloaded.
@Test(.timeLimit(.minutes(1))) func overCapacityAfterALostAnswerProvesNothing() async throws {
  let full = GatewayAnswer.problem(409, .init(reason: "over_capacity"))
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .fail, full, full, full, .started(RequestID.r1))
  let (signer, clock) = (FakeSigner(), RecordingClock())

  await #expect(throws: ProviderError.outcomeUnknown) {
    try await transport(gateway, signer, clock).send(providerRequest())
  }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }

  #expect(gateway.calls("startModelRequest").count == 5)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(clock.slept == [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
}

@Test(.timeLimit(.minutes(1))) func overCapacityPastTheWaitsIsOverloaded() async throws {
  let full = GatewayAnswer.problem(409, .init(reason: "over_capacity"))
  let gateway = FakeGateway()
  gateway.script("startModelRequest", full, full, full, full)
  let clock = RecordingClock()

  await #expect(throws: FinalProviderError(.overloaded)) {
    try await transport(gateway, FakeSigner(), clock).send(providerRequest())
  }
  #expect(gateway.calls("startModelRequest").count == 4)
  #expect(clock.slept == [.seconds(1), .seconds(2), .seconds(4)])
}

// MARK: Listing again

/// A raised price is learned by listing the routes again, and the start signed again for the new reservation
/// (lifted from the review's fifth probe).
@Test(.timeLimit(.minutes(1))) func aMaxCostRefusalListsTheRoutesAgain() async throws {
  var dearer = quickRoute
  dearer.prices.output *= 2
  let gateway = FakeGateway()
  gateway.script("listModelRoutes", .routes([quickRoute]), .routes([dearer]))
  gateway.script(
    "startModelRequest", .problem(409, .init(reason: "max_cost_exceeded", reservation: 999)),
    .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()

  _ = await collect(try await transport(gateway, signer).send(providerRequest()))

  #expect(gateway.calls("listModelRoutes").count == 2)
  let costs = signer.signed.map(\.maxCost)
  #expect(costs.count == 2)
  #expect(costs.last ?? 0 > costs.first ?? 0)
}

@Test(.timeLimit(.minutes(1))) func aSecondMaxCostRefusalEndsTheRequest() async throws {
  let refused = GatewayAnswer.problem(409, .init(reason: "max_cost_exceeded", reservation: 999))
  let gateway = FakeGateway()
  gateway.script("startModelRequest", refused, refused)

  await #expect(throws: FinalProviderError(.badRequest("max cost exceeded"))) {
    try await transport(gateway).send(providerRequest())
  }
  #expect(gateway.calls("listModelRoutes").count == 2)
  #expect(gateway.calls("startModelRequest").count == 2)
}

/// A bound the gateway refuses lists the routes again, and the request is shaped again, from what it asked, to the
/// route listed then.
@Test(.timeLimit(.minutes(1))) func aBoundRefusalListsTheRoutesAgainAndShapesTheRequestToThem() async throws {
  var smaller = quickRoute
  smaller.max_tokens = 8_000
  smaller.efforts = ["high"]
  let gateway = FakeGateway()
  gateway.script("listModelRoutes", .routes([quickRoute]), .routes([smaller]))
  gateway.script(
    "startModelRequest", .problem(400, .init(reason: "invalid_body", detail: "max_tokens_out_of_range")),
    .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())

  let read = await collect(
    try await transport(gateway, signer, adjustments: adjustments).send(providerRequest()))

  #expect(read.lines == replyLines)
  #expect(gateway.calls("listModelRoutes").count == 2)
  #expect(gateway.calls("startModelRequest").count == 2)
  let signed = try signer.signed.map(signedRequest)
  #expect(signed.map { $0["max_tokens"] } == [.integer(64_000), .integer(8_000)])
  #expect(
    signed.map { $0["output_config"] } == [
      .object(["effort": .string("low")]), .object(["effort": .string("high")]),
    ])
  #expect(signer.signed[1].maxCost < signer.signed[0].maxCost)
  #expect(
    adjustments.told == [
      .init(route: "quick", effort: .init(from: "low", to: "high"), droppedFallbacks: false)
    ])
}

/// The routes are listed again once the control session that listed them is opened again.
@Test(.timeLimit(.minutes(1))) func aReopenedControlSessionListsTheRoutesAgain() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .fail, .started(RequestID.r1), .started(RequestID.r2))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)),
    .stream(streamAnswer(reply, at: 0, end: completed)))
  let fleet = transport(gateway)

  _ = await collect(try await fleet.send(providerRequest()))
  _ = await collect(try await fleet.send(providerRequest()))

  #expect(gateway.calls("listModelRoutes").map(\.session) == [1, 2])
}

// MARK: Canceling a start

/// A send canceled while its start is out lets the start finish, then cancels the request it started.
@Test(.timeLimit(.minutes(1))) func aSendCanceledWhileItsStartIsOutCancelsWhatItStarted() async throws {
  let gate = Gate()
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .gated(gate, .started(RequestID.r1)))
  let fleet = transport(gateway)
  let sending = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 1 }

  sending.cancel()
  gate.open()

  await #expect(throws: CancellationError.self) { try await sending.value }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
  #expect(gateway.calls("readModelStream").isEmpty)
}

/// A start whose answer is lost as its send is canceled is sent again, the same bytes, to learn its id and cancel it.
@Test(.timeLimit(.minutes(1))) func aSendCanceledAsItsStartsAnswerIsLostLearnsTheIdAndCancels() async throws {
  let gate = Gate()
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .gated(gate, .fail), .started(RequestID.r1))
  let signer = FakeSigner()
  let fleet = transport(gateway, signer)
  let sending = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 1 }

  sending.cancel()
  gate.open()

  await #expect(throws: CancellationError.self) { try await sending.value }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }
  let starts = gateway.calls("startModelRequest")
  #expect(starts.count == 2)
  #expect(starts.first?.body == starts.last?.body)
  #expect(signer.signed.count == 1)
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
  #expect(gateway.calls("readModelStream").isEmpty)
}

/// A send canceled while its start waits for its turn behind another's never sends it (lifted from the review's
/// sixth probe). The start handed over first still runs, and is not canceled.
@Test(.timeLimit(.minutes(1))) func aSendCanceledWhileItsStartWaitsForItsTurnSendsNothing() async throws {
  let gate = Gate()
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .gated(gate, .started(RequestID.rA)), .started(RequestID.rB))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()
  let fleet = transport(gateway, signer)
  _ = try? await fleet.send(noRouteRequest)
  let first = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 1 }
  let second = Task { try await fleet.send(providerRequest()) }
  try await waitFor { signer.signed.count == 2 }
  try await Task.sleep(for: .milliseconds(50))

  second.cancel()
  try await Task.sleep(for: .milliseconds(50))
  gate.open()

  let read = await collect(try await first.value)
  await #expect(throws: CancellationError.self) { try await second.value }
  try await Task.sleep(for: .milliseconds(50))
  #expect(read.lines == replyLines)
  #expect(gateway.calls("startModelRequest").count == 1)
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

/// A send canceled while its turn's session is being opened sends nothing once the open is done.
@Test(.timeLimit(.minutes(1))) func aSendCanceledWhileItsSessionOpensSendsNothing() async throws {
  let (first, opening) = (Gate(), Gate())
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .gated(first, .fail), .started(RequestID.rA))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  gateway.holdOpen(2, until: opening)
  let signer = FakeSigner()
  let fleet = transport(gateway, signer)
  _ = try? await fleet.send(noRouteRequest)
  let sendingA = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 1 }
  let sendingB = Task { try await fleet.send(providerRequest()) }
  try await waitFor { signer.signed.count == 2 }
  try await Task.sleep(for: .milliseconds(50))
  // A's session fails, and B's turn opens the next, which waits.
  first.open()
  try await waitFor { gateway.opens == 2 }

  sendingB.cancel()
  try await Task.sleep(for: .milliseconds(50))
  opening.open()

  await #expect(throws: CancellationError.self) { try await sendingB.value }
  let read = await collect(try await sendingA.value)
  #expect(read.lines == replyLines)
  let starts = gateway.calls("startModelRequest")
  #expect(starts.count == 2)
  #expect(Set(starts.map(\.body)).count == 1)
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

/// A start whose session took so long to open that its object is nearly expired is not sent.
@Test(.timeLimit(.minutes(1))) func aStartNearItsExpiryOnceItsSessionOpenedIsNotSent() async throws {
  let (first, clock) = (Gate(), RecordingClock())
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .gated(first, .fail))
  gateway.holdOpen(2, advancing: clock, by: .seconds(116))
  let signer = FakeSigner()
  let fleet = transport(gateway, signer, clock)
  _ = try? await fleet.send(noRouteRequest)
  let sendingA = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 1 }
  let sendingB = Task { try await fleet.send(providerRequest()) }
  try await waitFor { signer.signed.count == 2 }
  try await Task.sleep(for: .milliseconds(50))

  first.open()

  // Nothing of B was sent, so it may be signed again.
  await #expect(throws: ProviderError.unreachable) { try await sendingB.value }
  _ = await sendingA.result
  #expect(gateway.opens == 2)
  #expect(gateway.calls("startModelRequest").count == 1)
}

/// A late cancel still has resends of its own to learn the id, however many the send used.
@Test(.timeLimit(.minutes(1))) func aLateCancelHasResendsOfItsOwn() async throws {
  let gate = Gate()
  let gateway = FakeGateway()
  gateway.script(
    "startModelRequest", .fail, .fail, .gated(gate, .fail), .fail, .fail, .started(RequestID.r1))
  let signer = FakeSigner()
  let fleet = transport(gateway, signer)
  let sending = Task { try await fleet.send(providerRequest()) }
  try await waitFor { gateway.calls("startModelRequest").count == 3 }

  sending.cancel()
  gate.open()

  await #expect(throws: CancellationError.self) { try await sending.value }
  try await waitFor { !gateway.calls("cancelModelRequest").isEmpty }
  #expect(gateway.calls("startModelRequest").count == 6)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(gateway.calls("cancelModelRequest").map(\.path) == ["/model/requests/\(RequestID.r1)/cancel"])
}

/// A send canceled while it waits to send a refused start again ends at once: nothing of it was carried out.
@Test(.timeLimit(.minutes(1))) func aSendCanceledInItsWaitEndsAtOnce() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .problem(409, .init(reason: "over_capacity")), .started(RequestID.r1))
  let clock = HoldingClock()
  let fleet = transport(gateway, FakeSigner(), clock)
  let sending = Task { try await fleet.send(providerRequest()) }
  try await waitFor { clock.sleeps == 1 }

  sending.cancel()

  await #expect(throws: CancellationError.self) { try await sending.value }
  try await Task.sleep(for: .milliseconds(50))
  #expect(gateway.calls("startModelRequest").count == 1)
  #expect(gateway.calls("cancelModelRequest").isEmpty)
}

// MARK: Requests

@Test(.timeLimit(.minutes(1))) func anUpstreamErrorIsTheProvidersStatus() async throws {
  let body = Array(#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#.utf8)
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream",
    .stream(streamAnswer(body, at: 0, status: 529, end: .init(state: "completed", length: Int64(body.count))))
  )

  let response = try await transport(gateway).send(providerRequest())
  let read = await collect(response)

  #expect(response.status == 529)
  #expect(read.lines == [String(decoding: body, as: UTF8.self)])
}

/// Only the headers the provider layer reads are handed on: none of the provider's others, such as a cookie.
@Test(.timeLimit(.minutes(1))) func onlyFourOfTheHeadsHeadersAreHandedOn() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  var answer = streamAnswer(reply, at: 0, end: completed)
  answer.upstream?.headers.additionalProperties = [
    "Content-Type": "text/event-stream", "Retry-After": "3", "X-Should-Retry": "true", "Request-Id": "req_1",
    "Set-Cookie": "x=y", "X-Internal": "z", "anthropic-ratelimit-requests-remaining": "9",
  ]
  gateway.script("readModelStream", .stream(answer))

  let response = try await transport(gateway).send(providerRequest())
  _ = await collect(response)

  #expect(
    response.headers == [
      "content-type": "text/event-stream", "retry-after": "3", "x-should-retry": "true",
      "request-id": "req_1",
    ])
}

/// Of names that differ only in case the one that sorts first is kept, so the same head is always handed on alike.
@Test(.timeLimit(.minutes(1))) func aHeaderNamedTwiceInTwoCasesKeepsOneAlike() async throws {
  var kept: Set<String> = []
  for _ in 0..<8 {
    let gateway = FakeGateway()
    gateway.script("startModelRequest", .started(RequestID.r1))
    var answer = streamAnswer(reply, at: 0, end: completed)
    answer.upstream?.headers.additionalProperties = [
      "retry-after": "1", "Retry-After": "2", "RETRY-AFTER": "3",
    ]
    gateway.script("readModelStream", .stream(answer))

    let response = try await transport(gateway).send(providerRequest())
    _ = await collect(response)

    #expect(response.headers.keys.sorted() == ["retry-after"])
    kept.insert(response.headers["retry-after"] ?? "")
  }
  #expect(kept == ["3"])
}

/// 101 bytes are 51 tokens at the dearest input price, a fallback's cache write, and the route's 64 000 at the
/// dearest output price: (51 × 2 500 000 + 64 000 × 10 000 000) / 10^6 = 640 127.5, rounded up.
@Test(.timeLimit(.minutes(1))) func theMaxCostIsTheGatewaysReservation() async throws {
  let fallbackPrices = Components.Schemas.ModelPrices(
    input: 2_000_000, output: 10_000_000, cache_write: 2_500_000, cache_read: 200_000)
  let route = Components.Schemas.ModelRoute(
    name: "default", dialect: "anthropic-messages", model: "claude-opus-5-5", max_tokens: 64_000,
    prices: quickPrices, versions: ["2026-10-21"], betas: ["server-side-fallback-2026-07-01"], efforts: [],
    fallbacks: true, fallback_prices: .init(additionalProperties: ["claude-sonnet-5-5": fallbackPrices]))
  let gateway = FakeGateway(routes: [.init(quickRoute.name, model: "other"), route])
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let request = providerRequest(
    [
      "model": .string("claude-opus-5-5"), "max_tokens": .integer(64_000), "fallbacks": .string("default"),
    ], bytes: 101, beta: "server-side-fallback-2026-07-01")

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(request))

  #expect(request.body.count == 101)
  #expect(signer.signed == [.init(route: "default", body: request.body, maxCost: 640_128)])
  #expect(
    gateway.calls("startModelRequest").map { $0.query("beta") } == [["server-side-fallback-2026-07-01"]])
  // The route takes fallbacks, so nothing of them was dropped.
  #expect(adjustments.told.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func noHeaderOfTheRequestReachesTheGateway() async throws {
  let (key, token) = ("fake-key-\(UUID().uuidString)", "fake-token-\(UUID().uuidString)")
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  var request = providerRequest()
  request.headers["x-api-key"] = key
  request.headers["authorization"] = "Bearer \(token)"

  _ = await collect(try await transport(gateway).send(request))

  let calls = gateway.calls
  #expect(calls.count == 3)
  for call in calls {
    #expect(call.headers[.authorization] == nil)
    #expect(call.headers.contains { $0.name.canonicalName == "x-api-key" } == false)
    #expect(!call.headers.contains { $0.value.contains(key) || $0.value.contains(token) })
    #expect(!call.path.contains(key) && !call.path.contains(token))
    #expect(call.body.range(of: Data(key.utf8)) == nil && call.body.range(of: Data(token.utf8)) == nil)
  }
  #expect(gateway.calls("startModelRequest").map { $0.query("version") } == [["2026-10-21"]])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["max_tokens": JSONValue.integer(0)], nil, "max_tokens_out_of_range"),
    (["max_tokens": .integer(-1)], nil, "max_tokens_out_of_range"),
    (["max_tokens": .string("64000")], nil, "max_tokens_out_of_range"),
    (["output_config": .object(["effort": .string("turbo")])], nil, "effort_not_allowed"),
    ([:], "context-1m-2025-08-07", "beta_not_allowed"),
    ([:], "server-side-fallback-2026-07-01, context-1m-2025-08-07", "beta_not_allowed"),
  ])
func aRequestPastItsRoutesBoundsIsNeverStarted(
  members: [String: JSONValue], beta: String?, refusal: String
) async throws {
  let gateway = FakeGateway()
  let signer = FakeSigner()

  await #expect(throws: FinalProviderError(.badRequest(refusal))) {
    try await transport(gateway, signer).send(providerRequest(members, beta: beta))
  }
  #expect(gateway.calls("startModelRequest").isEmpty)
  #expect(signer.signed.isEmpty)
}

/// The provider request must fit in a start body with its signed object, its length and its salt.
@Test(.timeLimit(.minutes(1))) func aStartBodyPastItsLimitIsNeverSent() async throws {
  let gateway = FakeGateway()
  let signer = FakeSigner(
    objectSize: ModelRequestObject.maximumStartSize - 36 - providerRequest().body.count + 1)

  await #expect(throws: FinalProviderError(.badRequest("body_too_large"))) {
    try await transport(gateway, signer).send(providerRequest())
  }
  #expect(gateway.calls("startModelRequest").isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aStartBodyAtItsLimitIsSent() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner(objectSize: ModelRequestObject.maximumStartSize - 36 - providerRequest().body.count)

  _ = await collect(try await transport(gateway, signer).send(providerRequest()))

  #expect(gateway.calls("startModelRequest").map(\.body.count) == [ModelRequestObject.maximumStartSize])
}

// MARK: Shaping a request to its route

/// A max_tokens above the route's is lowered to it before the start is signed: the bytes signed and sent, and the
/// reservation, are those of the request as if it had asked for the route's, and nothing is told of it.
@Test(.timeLimit(.minutes(1))) func aMaxTokensAboveTheRoutesIsLoweredToIt() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let asked = providerRequest(["max_tokens": .integer(100_000)], bytes: 201)
  let bound = providerRequest(bytes: 200)

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(asked))

  #expect(asked.body.count == 201)
  // 100 tokens at 1 250 000 and 64 000 at 5 000 000: (125 000 000 + 320 000 000 000) / 10^6, rounded up.
  #expect(signer.signed == [.init(route: "quick", body: bound.body, maxCost: 320_125)])
  let start = try ModelStart(parsing: try #require(gateway.calls("startModelRequest").first).body)
  #expect(start.body == bound.body)
  #expect(adjustments.told.isEmpty)
}

/// An effort the route does not allow becomes the nearest it does in the order low, medium, high, xhigh, max, the
/// lower of two as near; one the route lists outside that order is never the nearest.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("medium", ["low", "high"], "low"), ("medium", ["high", "max"], "high"),
    ("xhigh", ["low", "max"], "max"),
    ("max", ["low", "medium", "high"], "high"), ("low", ["turbo", "high"], "high"),
  ])
func anEffortTheRouteDoesNotAllowBecomesTheNearestItDoes(
  asked: String, allowed: [String], sent: String
) async throws {
  var route = quickRoute
  route.efforts = allowed
  let gateway = FakeGateway(routes: [route])
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let request = providerRequest(["output_config": .object(["effort": .string(asked)])])

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(request))

  var expected = try JSONDecoder().decode(JSONValue.self, from: providerRequest().body)
  if case .object(var members) = expected {
    members["output_config"] = .object(["effort": .string(sent)])
    expected = .object(members)
  }
  #expect(try signer.signed.map(signedRequest) == [expected])
  #expect(
    adjustments.told == [.init(route: "quick", effort: .init(from: asked, to: sent), droppedFallbacks: false)]
  )
}

/// An effort the route lists is sent as it is, whether or not it is in the order.
@Test(.timeLimit(.minutes(1))) func anEffortTheRouteListsIsSentAsItIs() async throws {
  var route = quickRoute
  route.efforts = ["turbo"]
  let gateway = FakeGateway(routes: [route])
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let request = providerRequest(["output_config": .object(["effort": .string("turbo")])])

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(request))

  #expect(signer.signed.map(\.body) == [request.body])
  #expect(adjustments.told.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func anEffortOnARouteWithOnlyEffortsOutsideTheOrderIsNeverStarted()
  async throws
{
  var route = quickRoute
  route.efforts = ["turbo"]
  let gateway = FakeGateway(routes: [route])
  let (signer, adjustments) = (FakeSigner(), Adjustments())

  await #expect(throws: FinalProviderError(.badRequest("effort_not_allowed"))) {
    try await transport(gateway, signer, adjustments: adjustments).send(providerRequest())
  }
  #expect(gateway.calls("startModelRequest").isEmpty)
  #expect(signer.signed.isEmpty)
  #expect(adjustments.told.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aRequestWithNoMaxTokensIsNeverStarted() async throws {
  let gateway = FakeGateway()
  let signer = FakeSigner()
  let request = try removing("max_tokens", from: providerRequest())

  await #expect(throws: FinalProviderError(.badRequest("max_tokens_out_of_range"))) {
    try await transport(gateway, signer).send(request)
  }
  #expect(gateway.calls("startModelRequest").isEmpty)
  #expect(signer.signed.isEmpty)
}

/// On a route that takes no fallbacks, the request's `fallbacks` and its fallback betas are dropped, and told of;
/// every other beta the route allows is kept, and with none left no beta is named.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      ["fallbacks": JSONValue.string("default")], "server-side-fallback-2026-07-01, context-1m-2025-08-07",
      ["context-1m-2025-08-07"]
    ),
    (["fallbacks": .string("default")], nil, []),
    ([:], "server-side-fallback-2026-07-01", []),
  ])
func aFallbackOnARouteThatTakesNoneIsDropped(
  members: [String: JSONValue], beta: String?, kept: [String]
) async throws {
  var route = quickRoute
  route.betas = ["context-1m-2025-08-07"]
  let gateway = FakeGateway(routes: [route])
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let request = providerRequest(members, beta: beta)

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(request))

  // Only what was dropped changed: a body with nothing of it dropped is signed as it came.
  #expect(signer.signed.map(\.body) == [providerRequest().body])
  #expect(gateway.calls("startModelRequest").map { $0.query("beta") } == [kept])
  #expect(adjustments.told == [.init(route: "quick", effort: nil, droppedFallbacks: true)])
}

/// A request that keeps its route's bounds is signed as it came, and nothing is told of it.
@Test(.timeLimit(.minutes(1))) func nothingIsToldOfARequestThatKeepsItsRoutesBounds() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let request = providerRequest()

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(request))

  #expect(signer.signed.map(\.body) == [request.body])
  #expect(adjustments.told.isEmpty)
}

/// Only a request shaping changed is encoded again: one that keeps its bounds is signed byte for byte, its spacing
/// and member order as the client wrote them.
@Test(.timeLimit(.minutes(1))) func aRequestThatKeepsItsBoundsIsSignedByteForByte() async throws {
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let signer = FakeSigner()
  var request = providerRequest()
  request.body = Data(
    #"{ "stream": true, "model": "claude-haiku-5-5", "max_tokens": 64000, "output_config": {"effort": "low"} }"#
      .utf8)

  _ = await collect(try await transport(gateway, signer).send(request))

  #expect(signer.signed.map(\.body) == [request.body])
}

/// An adjustment is told once for a start, before it is sent, and not again as its bytes are sent again.
@Test(.timeLimit(.minutes(1))) func anAdjustmentIsToldOnceForAStartAndItsResends() async throws {
  let full = GatewayAnswer.problem(409, .init(reason: "over_capacity"))
  let gateway = FakeGateway()
  gateway.script("startModelRequest", full, full, .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let fleet = FleetModelTransport(sessions: gateway, signer: signer, clock: RecordingClock()) { adjustment in
    // Told before anything of the start is sent.
    #expect(gateway.calls("startModelRequest").isEmpty)
    adjustments.record(adjustment)
  }

  _ = await collect(
    try await fleet.send(providerRequest(["output_config": .object(["effort": .string("max")])])))

  #expect(gateway.calls("startModelRequest").count == 3)
  #expect(Set(gateway.calls("startModelRequest").map(\.body)).count == 1)
  #expect(signer.signed.count == 1)
  #expect(
    adjustments.told == [
      .init(route: "quick", effort: .init(from: "max", to: "high"), droppedFallbacks: false)
    ])
}

/// A route that lists no effort runs at the model's default, so a request's effort is dropped on it, whether or not
/// it is in the order, and told of; an `output_config` with nothing else in it goes with it.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (JSONValue.object(["effort": .string("low")]), nil as JSONValue?, "low"),
    (.object(["effort": .string("turbo")]), nil, "turbo"),
    (.object(["effort": .string("max"), "format": .string("x")]), .object(["format": .string("x")]), "max"),
  ])
func anEffortOnARouteWithNoneIsDropped(asked: JSONValue, sent: JSONValue?, effort: String) async throws {
  var route = quickRoute
  route.efforts = []
  let gateway = FakeGateway(routes: [route])
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())

  _ = await collect(
    try await transport(gateway, signer, adjustments: adjustments).send(
      providerRequest(["output_config": asked])))

  var expected = try JSONDecoder().decode(JSONValue.self, from: providerRequest().body)
  if case .object(var members) = expected {
    members["output_config"] = sent
    expected = .object(members)
  }
  #expect(try signer.signed.map(signedRequest) == [expected])
  #expect(
    adjustments.told == [.init(route: "quick", effort: .init(from: effort, to: nil), droppedFallbacks: false)]
  )
}

/// A request that names no effort is sent as it came on a route that lists none.
@Test(.timeLimit(.minutes(1))) func aRequestWithNoEffortOnARouteWithNoneIsSentAsItIs() async throws {
  var route = quickRoute
  route.efforts = []
  let gateway = FakeGateway(routes: [route])
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script("readModelStream", .stream(streamAnswer(reply, at: 0, end: completed)))
  let (signer, adjustments) = (FakeSigner(), Adjustments())
  let request = try removing("output_config", from: providerRequest())

  _ = await collect(try await transport(gateway, signer, adjustments: adjustments).send(request))

  #expect(signer.signed.map(\.body) == [request.body])
  #expect(adjustments.told.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aVersionTheRouteDoesNotListIsNeverStarted() async throws {
  let gateway = FakeGateway()
  var request = providerRequest()
  request.headers["anthropic-version"] = "2023-06-01"

  let signer = FakeSigner()

  await #expect(throws: FinalProviderError(.badRequest("version_not_allowed"))) {
    try await transport(gateway, signer).send(request)
  }
  #expect(gateway.calls("startModelRequest").isEmpty)
  #expect(signer.signed.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aTurnRunsThroughTheGateway() async throws {
  let cut = 50
  let gateway = FakeGateway()
  gateway.script("startModelRequest", .started(RequestID.r1))
  gateway.script(
    "readModelStream", .stream(streamAnswer(reply[..<cut], at: 0)),
    .stream(streamAnswer(reply[cut...], at: cut, end: completed)))
  let provider = AnthropicProvider(transport: transport(gateway))
  let request = ModelRequest(
    system: "system", messages: [ModelMessage(role: .operator_, parts: [.text("hi")])], tools: [],
    route: Route(name: "quick", provider: "anthropic", model: "claude-haiku-5-5", effort: "low"))

  var events: [ModelEvent] = []
  for try await event in provider.stream(request) { events.append(event) }

  #expect(events.contains(.textDelta("h\u{E9}llo \u{1F600}")))
  #expect(events.last == .stop(.endTurn))
  let start = try ModelStart(parsing: try #require(gateway.calls("startModelRequest").first).body)
  let body = try JSONDecoder().decode(JSONValue.self, from: start.body)
  #expect(body["model"] == .string("claude-haiku-5-5"))
  #expect(gateway.calls.allSatisfy { $0.headers[.authorization] == nil })
  #expect(gateway.calls("cancelModelRequest").isEmpty)
  #expect(!gateway.overlapped)
}

/// A condition that never holds fails the test once the wait's limit passes, well before the test's own.
@Test(.timeLimit(.minutes(1))) func aWaitForAConditionThatNeverHoldsFailsWithinItsLimit() async throws {
  let limit: Duration = .milliseconds(200)
  let start = ContinuousClock.now

  try await withKnownIssue {
    try await waitFor(within: limit) { false }
  } matching: { issue in
    issue.comments.contains { $0.rawValue.contains("did not hold within") }
  }

  let waited = ContinuousClock.now - start
  #expect(waited >= limit)
  // The limit given, not the default.
  #expect(waited < waitLimit)
}

// MARK: Helpers

/// A request for a model no route serves, refused before any start: it lists the routes.
private let noRouteRequest = providerRequest(["model": .string("none")])

private let turnRequest = ModelRequest(
  system: "system", messages: [ModelMessage(role: .operator_, parts: [.text("hi")])], tools: [],
  route: Route(name: "quick", provider: "anthropic", model: "claude-haiku-5-5", effort: "low"))

private func transport(
  _ gateway: FakeGateway, _ signer: FakeSigner = FakeSigner(),
  _ clock: any Clock<Duration> = RecordingClock(),
  adjustments: Adjustments = Adjustments()
) -> FleetModelTransport {
  FleetModelTransport(sessions: gateway, signer: signer, clock: clock) { adjustments.record($0) }
}

/// `request` without its body's member `name`.
private func removing(_ name: String, from request: HTTPRequestParts) throws -> HTTPRequestParts {
  var request = request
  if case .object(var members) = try JSONDecoder().decode(JSONValue.self, from: request.body) {
    members[name] = nil
    request.body = try JSONValue.object(members).encoded()
  }
  return request
}

/// The provider request a start was signed for, as JSON.
private func signedRequest(_ signed: FakeSigner.Signed) throws -> JSONValue {
  try JSONDecoder().decode(JSONValue.self, from: signed.body)
}

/// A request for the `quick` route as the provider makes it, with `members` over its own, padded to `bytes`.
private func providerRequest(
  _ members: [String: JSONValue] = [:], bytes: Int? = nil, beta: String? = nil
) -> HTTPRequestParts {
  var body: [String: JSONValue] = [
    "model": .string("claude-haiku-5-5"), "max_tokens": .integer(64_000), "stream": .bool(true),
    "output_config": .object(["effort": .string("low")]),
  ]
  body.merge(members) { _, new in new }
  if let bytes {
    body = body.filter { ["model", "max_tokens", "fallbacks"].contains($0.key) }
    let unpadded = (try? JSONValue.object(body.merging(["system": .string("")]) { $1 }).encoded().count) ?? 0
    body["system"] = .string(String(repeating: "x", count: max(0, bytes - unpadded)))
  }
  var headers = [
    "anthropic-version": "2026-10-21", "content-type": "application/json", "accept": "text/event-stream",
  ]
  if let beta { headers["anthropic-beta"] = beta }
  return HTTPRequestParts(
    url: URL(fileURLWithPath: "/v1/messages"), headers: headers,
    body: (try? JSONValue.object(body).encoded()) ?? Data())
}

private func collect(_ response: HTTPStreamResponse) async -> (lines: [String], error: (any Error)?) {
  var lines: [String] = []
  do {
    for try await line in response.lines { lines.append(line) }
    return (lines, nil)
  } catch {
    return (lines, error)
  }
}

/// How long ``waitFor(within:sourceLocation:_:)`` waits unless told otherwise, as CerebryteTestSupport's
/// `testWaitLimit` does: every test target shares one process, and other targets' signing, in debug builds, can
/// starve the shared thread pool for over 10 s, so a task here may wait that long to run. Well under the 1-minute
/// test limit.
private let waitLimit: Duration = .seconds(30)

/// Polls `condition`, a few milliseconds apart, until it holds. One that does not within `limit` fails the test at
/// the call, the line that names the condition, and throws, rather than hold the test until its time limit.
private func waitFor(
  within limit: Duration = waitLimit, sourceLocation: SourceLocation = #_sourceLocation,
  _ condition: () -> Bool
) async throws {
  let deadline = ContinuousClock.now + limit
  while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
  try #require(
    condition(), "the condition waited for at this line did not hold within \(limit)",
    sourceLocation: sourceLocation)
}

extension Components.Schemas.ModelRoute {
  fileprivate init(_ name: String, model: String) {
    self = quickRoute
    self.name = name
    self.model = model
  }
}
