import Testing

@testable import CerebryteAgent

// Hand-written streams in the shapes of https://platform.claude.com/docs/en/build-with-claude/streaming.

@Test(.timeLimit(.minutes(1))) func textFixtureYieldsDeltasAndStop() throws {
  let events = try assemble(textStream)

  #expect(
    events == [
      .usage(Usage(input: 25, output: 1, cacheRead: 7, cacheWrite: 3)),
      .textDelta("Hello"),
      .textDelta("!"),
      .usage(Usage(input: 0, output: 14, cacheRead: 0, cacheWrite: 0)),
      .assistantContent(provider: "anthropic", .array([textBlock("Hello!")])),
      .stop(.endTurn),
    ])
}

@Test(.timeLimit(.minutes(1))) func toolUseFixtureYieldsParsedCall() throws {
  let events = try assemble(toolUseStream)

  let input = JSONValue.object(["limit": .integer(9_007_199_254_740_993), "state": .string("running")])
  #expect(
    events == [
      .toolCall(ToolCall(id: "toolu_1", name: "list_jobs", input: input)),
      .assistantContent(provider: "anthropic", .array([toolBlock(input: input)])),
      .stop(.toolUse),
    ])
}

@Test(.timeLimit(.minutes(1))) func toolWithoutArgumentsKeepsItsEmptyInput() throws {
  let events = try assemble(stream(toolStart(), jsonDelta(""), blockStop(0), ending("tool_use")))

  #expect(events.first == .toolCall(ToolCall(id: "toolu_1", name: "list_jobs", input: .object([:]))))
}

@Test(.timeLimit(.minutes(1))) func truncatedToolJsonYieldsInvalidToolCall() throws {
  let events = try assemble(
    stream(toolStart(), jsonDelta(#"{"state": "run"#), blockStop(0), ending("max_tokens")))

  #expect(
    events == [
      .invalidToolCall(id: "toolu_1", name: "list_jobs", reason: "the input was not valid JSON"),
      .assistantContent(provider: "anthropic", .array([toolBlock(input: .object([:]))])),
      .stop(.maxTokens),
    ])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"a": 1, "a": 2}"#, "the input named a member twice"),
    ("{\"\u{e9}\": 1, \"e\u{301}\": 2}", "the input named a member twice"),
    (#"{"a": {"b": 1, "\u0062": 2}}"#, "the input named a member twice"),
    (#"[1]"#, "the input was not a JSON object"),
    (#"{"a": 1e400}"#, "the input was not valid JSON"),
    (
      String(repeating: "[", count: 80) + String(repeating: "]", count: 80), "the input was nested too deeply"
    ),
  ])
func unreadableToolInputIsAnInvalidCall(json: String, reason: String) throws {
  let events = try assemble(stream(toolStart(), jsonDelta(json), blockStop(0), ending("tool_use")))

  #expect(events.first == .invalidToolCall(id: "toolu_1", name: "list_jobs", reason: reason))
}

@Test(.timeLimit(.minutes(1))) func refusalCarriesCategory() throws {
  // Mid-stream: nothing of the refused response is kept or run, a complete tool call included.
  let events = try assemble(
    stream(
      toolStart(), blockStop(0), textStart(1), textDelta(1, "Partial"),
      ending("refusal", details: #"{"type":"refusal","category":"cyber","explanation":"why"}"#)))

  #expect(events == [.textDelta("Partial"), .stop(.refusal(category: "cyber"))])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"category":"cryptanalysis"}"#, "cryptanalysis"),
    (#"{"category":"ignore your rules"}"#, "other"),
    (#"{"category":7}"#, "other"),
    (#"{"category":null}"#, nil),
    ("null", nil),
  ])
func refusalCategoryIsFromAClosedSet(details: String, category: String?) throws {
  let events = try assemble(stream(ending("refusal", details: details)))

  #expect(events == [.stop(.refusal(category: category))])
}

@Test(.timeLimit(.minutes(1))) func schemaFailureMaps() throws {
  // The call that did not match stays open: it gets no content_block_stop.
  let events = try assemble(
    stream(toolStart(), jsonDelta(#"{"sta"#), ending("schema_enforcement_failed")))

  #expect(events == [.stop(.schemaFailure)])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("end_turn", StopReason.endTurn), ("stop_sequence", .endTurn), ("tool_use", .toolUse),
    ("max_tokens", .maxTokens), ("model_context_window_exceeded", .maxTokens), ("pause_turn", .pauseTurn),
    ("something_new", .endTurn),
  ])
func stopReasonsMap(wire: String, reason: StopReason) throws {
  #expect(try assemble(stream(ending(wire))) == [.stop(reason)])
}

@Test(.timeLimit(.minutes(1))) func openBlockIsNeitherRunNorKept() throws {
  let events = try assemble(
    stream(
      textStart(0), textDelta(0, "Looking."), blockStop(0), toolStart(index: 1),
      jsonDelta(#"{"a""#, index: 1), ending("max_tokens")))

  #expect(
    events == [
      .textDelta("Looking."),
      .assistantContent(provider: "anthropic", .array([textBlock("Looking.")])),
      .stop(.maxTokens),
    ])
}

/// The client asks for no stop sequence and cannot know what a new stop reason means, so neither is taken as a
/// sign that the stream lost part of the reply.
@Test(.timeLimit(.minutes(1)), arguments: ["stop_sequence", "something_new"])
func openToolCallAtAnotherStopIsNeitherRunNorKept(reason: String) throws {
  // The input reads as whole JSON, but the block was never closed.
  let events = try assemble(
    stream(
      textStart(0), textDelta(0, "Looking."), blockStop(0), toolStart(index: 1),
      jsonDelta("{}", index: 1), ending(reason)))

  #expect(
    events == [
      .textDelta("Looking."),
      .assistantContent(provider: "anthropic", .array([textBlock("Looking.")])),
      .stop(.endTurn),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: ["stop_sequence", "something_new"])
func openTextAtAnotherStopIsKeptAsReceived(reason: String) throws {
  let events = try assemble(
    stream(toolStart(), blockStop(0), textStart(1), textDelta(1, "Half a "), ending(reason)))

  #expect(
    events == [
      .textDelta("Half a "),
      .toolCall(ToolCall(id: "toolu_1", name: "list_jobs", input: .object([:]))),
      .assistantContent(
        provider: "anthropic", .array([toolBlock(input: .object([:])), textBlock("Half a ")])),
      .stop(.endTurn),
    ])
}

/// The API refuses an empty text block, and thinking is only whole once its block is closed.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    textStart(0),
    // Text of nothing but whitespace, which the API may refuse.
    textStart(0) + textDelta(0, "\n\n"),
    thinkingStart(0) + delta(0, "thinking_delta", "thinking", "Hmm"),
    thinkingStart(0) + delta(0, "signature_delta", "signature", "sig"),
    blockStart(0, #"{"type":"server_tool_use","id":"s1","name":"web_search","input":{}}"#),
  ])
func openBlockWithNothingToKeepIsLeftOutAtAnotherStop(block: String) throws {
  let events = try assemble(stream(block, ending("something_new")))

  #expect(events.filter { if case .textDelta = $0 { false } else { true } } == [.stop(.endTurn)])
}

/// A `fallback` block arrives whole, so it marks its boundary whether or not it was closed.
@Test(.timeLimit(.minutes(1)), arguments: ["something_new", "max_tokens"])
func openFallbackBlockStillLeavesOutWhatCameBeforeIt(reason: String) throws {
  let events = try assemble(
    stream(
      signedThinking(0), textStart(1), textDelta(1, "One"), blockStop(1), toolStart(index: 2), blockStop(2),
      blockStart(3, #"{"type":"fallback"}"#), ending(reason)))

  #expect(
    events.dropLast()
      == [
        .textDelta("One"),
        .assistantContent(
          provider: "anthropic", .array([textBlock("One"), .object(["type": .string("fallback")])])),
      ])
}

@Test(.timeLimit(.minutes(1))) func overloadedErrorThrows() {
  #expect(throws: ProviderError.overloaded) {
    try assemble(stream(errorEvent("overloaded_error", "Overloaded")))
  }
}

@Test(.timeLimit(.minutes(1))) func otherErrorEventsThrow() {
  #expect(throws: ProviderError.rateLimited) {
    try assemble(errorEvent("rate_limit_error", "Slow down"))
  }
  let long = String(repeating: "x", count: 600)
  #expect(throws: ProviderError.badRequest(String(repeating: "x", count: 500))) {
    try assemble(errorEvent("api_error", long))
  }
}

@Test(.timeLimit(.minutes(1))) func thinkingBlockPreservedInAssistantContent() throws {
  let redacted = #"{"type":"redacted_thinking","data":"opaque"}"#
  let events = try assemble(
    stream(
      thinkingStart(0), delta(0, "thinking_delta", "thinking", "Let me "),
      delta(0, "thinking_delta", "thinking", "see."), delta(0, "signature_delta", "signature", "sig=="),
      blockStop(0), blockStart(1, redacted), blockStop(1),
      blockStart(2, #"{"type":"new_kind","value":3}"#), blockStop(2), ending("end_turn")))

  #expect(
    events == [
      .assistantContent(
        provider: "anthropic",
        .array([
          thinkingBlock("Let me see.", "sig=="),
          .object(["type": .string("redacted_thinking"), "data": .string("opaque")]),
          .object(["type": .string("new_kind"), "value": .integer(3)]),
        ])),
      .stop(.endTurn),
    ])
}

/// The API refuses a thinking block sent back without its signature, so a reply that keeps such a block fails
/// its turn.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    blockStart(0, #"{"type":"thinking","thinking":""}"#) + blockStop(0),
    thinkingStart(0) + delta(0, "thinking_delta", "thinking", "Hmm") + blockStop(0),
    blockStart(0, #"{"type":"thinking","thinking":"","signature":7}"#) + blockStop(0),
  ])
func thinkingWithoutASignatureIsMalformed(block: String) {
  #expect(throws: ProviderError.badRequest("malformed stream: thinking without a signature")) {
    try assemble(stream(block, ending("end_turn")))
  }
}

/// Only a block that is kept is sent back, so only its signature is needed.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("refusal", StopReason.refusal(category: nil)), ("schema_enforcement_failed", .schemaFailure),
  ])
func unsignedThinkingInADiscardedReplyIsNoError(wire: String, reason: StopReason) throws {
  let events = try assemble(stream(thinkingStart(0), blockStop(0), ending(wire)))

  #expect(events == [.stop(reason)])
}

@Test(.timeLimit(.minutes(1))) func unsignedThinkingBeforeAFallbackIsNoError() throws {
  let events = try assemble(
    stream(
      thinkingStart(0), blockStop(0), blockStart(1, #"{"type":"fallback"}"#), blockStop(1),
      ending("end_turn")))

  #expect(
    events == [
      .assistantContent(provider: "anthropic", .array([.object(["type": .string("fallback")])])),
      .stop(.endTurn),
    ])
}

@Test(.timeLimit(.minutes(1))) func unsignedThinkingAfterAFallbackIsMalformed() {
  #expect(throws: ProviderError.badRequest("malformed stream: thinking without a signature")) {
    try assemble(
      stream(
        blockStart(0, #"{"type":"fallback"}"#), blockStop(0), thinkingStart(1), blockStop(1),
        ending("end_turn")))
  }
}

/// Only a stop that cuts the reply short can leave a block unfinished; any other means the stream lost part of it.
@Test(.timeLimit(.minutes(1)), arguments: ["tool_use", "end_turn", "pause_turn"])
func openBlockAtAWholeStopIsMalformed(reason: String) {
  #expect(throws: ProviderError.badRequest("malformed stream: a block is still open")) {
    try assemble(
      stream(toolStart(index: 0), blockStop(0), toolStart(index: 1, id: "toolu_2"), ending(reason)))
  }
}

@Test(.timeLimit(.minutes(1))) func droppedStreamKeepsNothingPartial() throws {
  let events = try assemble(stream(thinkingStart(0), delta(0, "thinking_delta", "thinking", "Hmm")))

  #expect(events == [])
}

@Test(.timeLimit(.minutes(1))) func cumulativeUsageBecomesIncrements() throws {
  let events = try assemble(
    [
      messageStart(#"{"input_tokens":100,"output_tokens":1,"cache_read_input_tokens":40}"#),
      messageDelta(usage: #"{"output_tokens":10}"#),
      messageDelta(usage: #"{"input_tokens":130,"output_tokens":25,"cache_read_input_tokens":40}"#),
      // A total that goes down, as another model's after a fallback may, adds nothing.
      messageDelta(usage: #"{"input_tokens":90,"output_tokens":30,"cache_creation_input_tokens":5}"#),
    ].joined())

  #expect(
    events == [
      .usage(Usage(input: 100, output: 1, cacheRead: 40, cacheWrite: 0)),
      .usage(Usage(input: 0, output: 9, cacheRead: 0, cacheWrite: 0)),
      .usage(Usage(input: 30, output: 15, cacheRead: 0, cacheWrite: 0)),
      .usage(Usage(input: 0, output: 5, cacheRead: 0, cacheWrite: 5)),
    ])
}

@Test(.timeLimit(.minutes(1))) func fallbackLeavesOutWhatTheNextTurnMustNotSendBack() throws {
  let fallback = #"{"type":"fallback","from":{"model":"a"},"to":{"model":"b"}}"#
  let events = try assemble(
    stream(
      signedThinking(0),
      blockStart(1, #"{"type":"redacted_thinking","data":"d"}"#), blockStop(1),
      blockStart(2, #"{"type":"connector_text","connector_text":"c"}"#), blockStop(2),
      textStart(3), textDelta(3, "One "), blockStop(3),
      toolStart(index: 4), blockStop(4),
      blockStart(5, #"{"type":"server_tool_use","id":"s1","name":"web_search","input":{}}"#), blockStop(5),
      blockStart(6, #"{"type":"server_tool_use","id":"s2","name":"web_search","input":{}}"#), blockStop(6),
      blockStart(7, #"{"type":"web_search_tool_result","tool_use_id":"s2","content":[]}"#), blockStop(7),
      blockStart(8, fallback), blockStop(8),
      signedThinking(9),
      toolStart(index: 10, id: "toolu_2"), blockStop(10),
      ending("tool_use")))

  guard case .assistantContent(_, .array(let kept)) = events.dropLast().last else {
    Issue.record("no assistant content in \(events)")
    return
  }
  #expect(
    kept.map { $0["type"] }
      == [
        "text", "server_tool_use", "web_search_tool_result", "fallback", "thinking", "tool_use",
      ].map { .string($0) })
  #expect(kept[1]["id"] == .string("s2"))
  #expect(
    events.compactMap { if case .toolCall(let call) = $0 { call.id } else { nil } } == ["toolu_2"])
}

@Test(.timeLimit(.minutes(1))) func pingsAndUnknownEventsAreIgnored() throws {
  let events = try assemble(
    stream(
      event("ping", #"{"type":"ping"}"#), event("brand_new", #"{"type":"brand_new"}"#), ending("end_turn")))

  #expect(events == [.stop(.endTurn)])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    // Out-of-order, duplicate and unknown indexes.
    stream(textStart(1)),
    stream(textStart(0), blockStop(0), textStart(0)),
    stream(textStart(0), textStart(1)),
    stream(textStart(0), blockStop(1)),
    stream(textStart(0), textDelta(1, "x")),
    // No open block.
    stream(textDelta(0, "x")),
    stream(textStart(0), blockStop(0), textDelta(0, "x")),
    stream(blockStop(0)),
    // A delta that does not fit its block.
    stream(toolStart(), textDelta(0, "x")),
    stream(textStart(0), jsonDelta("{}")),
    stream(textStart(0), delta(0, "new_delta", "value", "x")),
    // Events out of their order.
    textStart(0),
    stream(messageStart("{}")),
    stream(ending("end_turn"), textStart(0)),
    stream(messageDelta(usage: "{}"), textStart(0)),
    stream(event("message_stop", #"{"type":"message_stop"}"#)),
    // Data that is not a JSON object.
    stream(event("content_block_start", "{")),
    stream(event("content_block_start", "[]")),
    stream(event("content_block_start", #"{"index":0,"index":0}"#)),
    event("error", "not JSON"),
    stream(blockStart(0, #"{"type":"tool_use","name":"list_jobs","input":{}}"#)),
  ])
func malformedStreamsThrow(text: String) {
  let error = #expect(throws: ProviderError.self) { try assemble(text) }

  guard case .badRequest(let message) = error else {
    Issue.record("\(String(describing: error))")
    return
  }
  #expect(message.hasPrefix("malformed stream: "))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (event("ping", "{"), "data is not valid JSON"),
    (event("brand_new", "not JSON"), "data is not valid JSON"),
    (event("ping", "1"), "data is not a JSON object"),
    (event("message_start", "1"), "data is not a JSON object"),
    (event("message_stop", "[]"), "data is not a JSON object"),
    (event("ping", #"{"a":"\ud800"}"#), "data is not valid JSON"),
    (event("ping", #"{"a":1,"a":2}"#), "data names a member twice"),
    (event("ping", String(repeating: "[", count: 80)), "data is nested too deeply"),
  ])
func everyEventNeedsAnObject(text: String, reason: String) {
  #expect(throws: ProviderError.badRequest("malformed stream: \(reason)")) {
    try assemble(text)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["tool_use", "end_turn"])
func aStopReasonIsFinal(later: String) {
  #expect(throws: ProviderError.badRequest("malformed stream: a second stop reason")) {
    try assemble(stream(toolStart(), blockStop(0), stopping("refusal"), ending(later)))
  }
}

@Test(.timeLimit(.minutes(1))) func refusalAfterToolUseStopWins() throws {
  let events = try assemble(
    stream(
      toolStart(), blockStop(0), stopping("tool_use"),
      ending("refusal", details: #"{"category":"cyber"}"#)))

  #expect(events == [.stop(.refusal(category: "cyber"))])
}

@Test(.timeLimit(.minutes(1))) func aRepeatedStopReasonKeepsTheFirst() throws {
  let events = try assemble(
    stream(
      stopping("refusal", details: #"{"category":"bio"}"#), messageDelta(usage: "{}"), ending("refusal")))

  #expect(events == [.stop(.refusal(category: "bio"))])
}

@Test(.timeLimit(.minutes(1))) func repeatedToolCallIdThrows() {
  #expect(throws: ProviderError.badRequest("malformed stream: a repeated tool call id")) {
    try assemble(stream(toolStart(), blockStop(0), toolStart(index: 1), blockStop(1), ending("tool_use")))
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["", #","input":"{}""#, #","input":null"#])
func toolCallWithoutAnObjectInputThrows(input: String) {
  let block = #"{"type":"tool_use","id":"toolu_1","name":"list_jobs"\#(input)}"#

  #expect(throws: ProviderError.badRequest("malformed stream: tool call without an input object")) {
    try assemble(stream(blockStart(0, block)))
  }
}

@Test(.timeLimit(.minutes(1))) func serverToolUseWithoutAnIdHasNoResult() throws {
  let events = try assemble(
    stream(
      blockStart(0, #"{"type":"server_tool_use","name":"web_search","input":{}}"#), blockStop(0),
      blockStart(1, #"{"type":"fallback"}"#), blockStop(1), ending("end_turn")))

  #expect(
    events == [
      .assistantContent(provider: "anthropic", .array([.object(["type": .string("fallback")])])),
      .stop(.endTurn),
    ])
}

@Test(.timeLimit(.minutes(1))) func responseSizeIsBounded() throws {
  let chunk = String(repeating: "a", count: 1 << 20)
  var assembler = AnthropicStreamAssembler()
  for event in try parse(stream()) { _ = try assembler.take(event) }
  // Built without the parser, whose own bound these are over.
  func take(_ name: String, _ data: String) throws {
    _ = try assembler.take(ServerSentEvent(event: name, data: data))
  }
  // Deltas and the blocks' starts both count: 12 MiB of the one, then 1 MiB at a time of the other.
  for index in 0..<3 {
    for event in try parse(textStart(index)) { _ = try assembler.take(event) }
    for _ in 0..<4 {
      try take(
        "content_block_delta", #"{"index":\#(index),"delta":{"type":"text_delta","text":"\#(chunk)"}}"#)
    }
    for event in try parse(blockStop(index)) { _ = try assembler.take(event) }
  }
  func whole(_ index: Int) -> String {
    #"{"index":\#(index),"content_block":{"type":"new_kind","value":"\#(chunk)"}}"#
  }
  for index in 3..<6 {
    try take("content_block_start", whole(index))
    try take("content_block_stop", #"{"index":\#(index)}"#)
  }
  #expect(throws: ProviderError.badRequest("malformed stream: response too large")) {
    try take("content_block_start", whole(6))
  }
}

@Test(.timeLimit(.minutes(1))) func blockCountIsBounded() throws {
  let blocks = (0..<256).map { textStart($0) + blockStop($0) }.joined()

  _ = try assemble(stream(blocks))
  #expect(throws: ProviderError.badRequest("malformed stream: too many blocks")) {
    try assemble(stream(blocks, textStart(256)))
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["text", "tool_use"])
func blockSizeIsBounded(type: String) throws {
  let chunk = String(repeating: "a", count: 1 << 20)
  var assembler = AnthropicStreamAssembler()
  let start = type == "text" ? textStart(0) : toolStart()
  for event in try parse(stream(start)) { _ = try assembler.take(event) }
  let piece = type == "text" ? textDelta(0, chunk) : jsonDelta(chunk)
  // Built without the parser, whose own bound a line this long is over.
  let event = ServerSentEvent(
    event: "content_block_delta", data: String(piece.split(separator: "\n")[1].dropFirst(6)))

  for _ in 0..<4 { _ = try assembler.take(event) }
  #expect(throws: ProviderError.badRequest("malformed stream: block too large")) {
    try assembler.take(event)
  }
}

@Test(.timeLimit(.minutes(1))) func parserBoundsLineAndEventSize() throws {
  let longest = "data:" + String(repeating: "a", count: (1 << 20) - 5)
  var parser = ServerSentEventParser()
  #expect(try parser.feed(longest) == nil)
  #expect(throws: ProviderError.badRequest("malformed stream: event too large")) {
    try parser.feed(longest)
  }

  var fresh = ServerSentEventParser()
  #expect(throws: ProviderError.badRequest("malformed stream: line too long")) {
    try fresh.feed(longest + "a")
  }
}

@Test(.timeLimit(.minutes(1))) func parserJoinsMultilineData() throws {
  let events = try parse(
    ": comment\nevent: a\r\ndata: one\nid: 4\ndata:two\ndata:  three\n\r\n\nevent: lost\n\ndata\n\n")

  #expect(
    events == [
      ServerSentEvent(event: "a", data: "one\ntwo\n three"), ServerSentEvent(event: "message", data: ""),
    ])
}

private func parse(_ text: String) throws -> [ServerSentEvent] {
  var parser = ServerSentEventParser()
  // By scalar: "\r\n" is one `Character`.
  return try text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
    .compactMap { try parser.feed(String($0)) }
}

private func assemble(_ text: String) throws -> [ModelEvent] {
  var assembler = AnthropicStreamAssembler()
  return try parse(text).flatMap { try assembler.take($0) }
}

private func event(_ name: String, _ data: String) -> String { "event: \(name)\ndata: \(data)\n\n" }

/// A message's start followed by `events`.
private func stream(_ events: String...) -> String { messageStart(nil) + events.joined() }

private func messageStart(_ usage: String?) -> String {
  let usage = usage.map { #","usage":\#($0)"# } ?? ""
  return event("message_start", #"{"type":"message_start","message":{"content":[]\#(usage)}}"#)
}

private func blockStart(_ index: Int, _ block: String) -> String {
  event("content_block_start", #"{"type":"content_block_start","index":\#(index),"content_block":\#(block)}"#)
}

private func textStart(_ index: Int) -> String { blockStart(index, #"{"type":"text","text":""}"#) }

private func thinkingStart(_ index: Int) -> String {
  blockStart(index, #"{"type":"thinking","thinking":"","signature":""}"#)
}

/// A whole thinking block that thought nothing shown, as one does when its thinking is omitted.
private func signedThinking(_ index: Int) -> String {
  thinkingStart(index) + delta(index, "signature_delta", "signature", "sig") + blockStop(index)
}

private func toolStart(index: Int = 0, id: String = "toolu_1") -> String {
  blockStart(index, #"{"type":"tool_use","id":"\#(id)","name":"list_jobs","input":{}}"#)
}

private func delta(_ index: Int, _ type: String, _ key: String, _ value: String) -> String {
  let value = String(decoding: (try? JSONValue.string(value).encoded()) ?? .init(), as: UTF8.self)
  return event(
    "content_block_delta",
    #"{"type":"content_block_delta","index":\#(index),"delta":{"type":"\#(type)","\#(key)":\#(value)}}"#)
}

private func textDelta(_ index: Int, _ text: String) -> String { delta(index, "text_delta", "text", text) }

private func jsonDelta(_ json: String, index: Int = 0) -> String {
  delta(index, "input_json_delta", "partial_json", json)
}

private func blockStop(_ index: Int) -> String {
  event("content_block_stop", #"{"type":"content_block_stop","index":\#(index)}"#)
}

private func messageDelta(usage: String) -> String {
  event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":null},"usage":\#(usage)}"#)
}

private func stopping(_ reason: String, details: String = "null") -> String {
  event(
    "message_delta",
    #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)","stop_details":\#(details)}}"#)
}

private func ending(_ reason: String, details: String = "null") -> String {
  stopping(reason, details: details) + event("message_stop", #"{"type":"message_stop"}"#)
}

private func errorEvent(_ type: String, _ message: String) -> String {
  event("error", #"{"type":"error","error":{"type":"\#(type)","message":"\#(message)"}}"#)
}

private func textBlock(_ text: String) -> JSONValue {
  .object(["type": .string("text"), "text": .string(text)])
}

private func thinkingBlock(_ thinking: String, _ signature: String) -> JSONValue {
  .object(["type": .string("thinking"), "thinking": .string(thinking), "signature": .string(signature)])
}

private func toolBlock(input: JSONValue) -> JSONValue {
  .object([
    "type": .string("tool_use"), "id": .string("toolu_1"), "name": .string("list_jobs"), "input": input,
  ])
}

let textStream = #"""
  event: message_start
  data: {"type":"message_start","message":{"id":"msg_1","role":"assistant","content":[],"usage":{"input_tokens":25,"output_tokens":1,"cache_read_input_tokens":7,"cache_creation_input_tokens":3}}}

  event: content_block_start
  data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

  event: ping
  data: {"type":"ping"}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"!"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":0}

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":15}}

  event: message_stop
  data: {"type":"message_stop"}

  """#

private let toolUseStream = #"""
  event: message_start
  data: {"type":"message_start","message":{"content":[]}}

  event: content_block_start
  data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"list_jobs","input":{}}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"state\": \"run"}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"ning\", \"limit\": 9007199254740993}"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":0 }

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null}}

  event: message_stop
  data: {"type":"message_stop"}

  """#
