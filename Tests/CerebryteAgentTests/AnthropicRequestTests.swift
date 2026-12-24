import Foundation
import Testing

@testable import CerebryteAgent

@Test(.timeLimit(.minutes(1))) func bodyMatchesGolden() throws {
  let parts = try AnthropicRequest.make(goldenRequest, credential: fakeCredential(.apiKey))

  #expect(String(decoding: parts.body, as: UTF8.self) == golden)
  #expect(parts.url == URL(string: "https://api.anthropic.com/v1/messages"))
}

@Test(.timeLimit(.minutes(1))) func assistantProviderContentReplayedVerbatim() throws {
  let content = JSONValue.array([
    .object(["type": .string("thinking"), "thinking": .string(""), "signature": .string("abc")]),
    .object(["type": .string("text"), "text": .string("Done.")]),
  ])
  let assistant = ModelMessage(
    role: .assistant, parts: [.text("ignored when the provider's own content is present")],
    providerContent: ["anthropic": content, "other": .string("not ours")])
  let request = request(messages: [operatorText("Hi"), assistant, operatorText("Again")])

  let messages = try body(of: request)["messages"]

  #expect(
    messages
      == .array([
        userText("Hi"), .object(["role": .string("assistant"), "content": content]), userText("Again"),
      ]))
}

@Test(.timeLimit(.minutes(1))) func apiKeyUsesBearerHeader() throws {
  let secret = fakeValue()
  let parts = try AnthropicRequest.make(
    request(), credential: Credential(kind: .apiKey(secret), source: "test"))

  #expect(parts.headers["authorization"] == "Bearer \(secret)")
  #expect(parts.headers["x-api-key"] == nil)
  #expect(parts.headers.keys.filter { ["authorization", "x-api-key"].contains($0.lowercased()) }.count == 1)
  #expect(!String(decoding: parts.body, as: UTF8.self).contains(secret))
}

@Test(.timeLimit(.minutes(1))) func bearerTokenUsesBearerHeader() throws {
  let secret = fakeValue()
  let parts = try AnthropicRequest.make(
    request(), credential: Credential(kind: .bearer(secret), source: "test"))

  #expect(parts.headers["authorization"] == "Bearer \(secret)")
  #expect(parts.headers["x-api-key"] == nil)
  #expect(parts.headers.keys.filter { ["authorization", "x-api-key"].contains($0.lowercased()) }.count == 1)
  #expect(!String(decoding: parts.body, as: UTF8.self).contains(secret))
}

@Test(.timeLimit(.minutes(1))) func fixedHeadersAreSent() throws {
  let headers = try AnthropicRequest.make(request(), credential: fakeCredential(.bearer)).headers

  #expect(headers["anthropic-version"] == "2026-10-21")
  #expect(headers["content-type"] == "application/json")
  #expect(headers["accept"] == "text/event-stream")
}

@Test(.timeLimit(.minutes(1))) func noTemperatureOrBudgetTokens() throws {
  let text = String(
    decoding: try AnthropicRequest.make(goldenRequest, credential: fakeCredential(.apiKey)).body,
    as: UTF8.self)
  let body = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))

  for field in ["temperature", "top_p", "top_k", "budget_tokens"] { #expect(!text.contains("\"\(field)\"")) }
  #expect(body["thinking"] == .object(["type": .string("adaptive")]))
  #expect(body["tool_choice"] == .object(["type": .string("auto")]))
  #expect(body["max_tokens"] == .integer(64_000))
  #expect(body["stream"] == .bool(true))
}

/// A request with no tools sends neither `tools` nor `tool_choice`, which the API takes only together with tools.
@Test(.timeLimit(.minutes(1))) func noToolsSendsNoToolKeys() throws {
  let body = try body(of: request(tools: []))

  #expect(body["tools"] == nil)
  #expect(body["tool_choice"] == nil)
  #expect(body["messages"] != nil)
}

@Test(.timeLimit(.minutes(1))) func serverSideFallbackForOpus() throws {
  let parts = try AnthropicRequest.make(
    request(model: "claude-opus-5-6"), credential: fakeCredential(.apiKey))

  #expect(try body(of: parts)["fallbacks"] == .string("default"))
  #expect(parts.headers["anthropic-beta"] == "server-side-fallback-2026-07-01")
}

@Test(.timeLimit(.minutes(1))) func noServerSideFallbackForHaiku() throws {
  let parts = try AnthropicRequest.make(
    request(model: "claude-haiku-5-5"), credential: fakeCredential(.apiKey))

  #expect(try body(of: parts)["fallbacks"] == nil)
  #expect(parts.headers["anthropic-beta"] == nil)
}

@Test(.timeLimit(.minutes(1))) func consecutiveOperatorMessagesMerge() throws {
  let request = request(messages: [
    operatorText("Cancel it."),
    ModelMessage(
      role: .assistant, parts: [.toolCall(ToolCall(id: "toolu_1", name: "t", input: .object([:])))]),
    ModelMessage(
      role: .operator_, parts: [.text("first"), .toolResult(id: "toolu_1", content: "ok", isError: false)]),
    operatorText("second"),
    ModelMessage(role: .operator_, parts: [.toolResult(id: "toolu_2", content: "no", isError: true)]),
  ])

  let messages = try body(of: request)["messages"]

  #expect(
    messages
      == .array([
        userText("Cancel it."),
        .object([
          "role": .string("assistant"),
          "content": .array([
            .object([
              "type": .string("tool_use"), "id": .string("toolu_1"), "name": .string("t"),
              "input": .object([:]),
            ])
          ]),
        ]),
        .object([
          "role": .string("user"),
          "content": .array([
            toolResult("toolu_1", "ok", false), toolResult("toolu_2", "no", true), textBlock("first"),
            textBlock("second"),
          ]),
        ]),
      ]))
}

@Test(.timeLimit(.minutes(1))) func lastMessageFromAssistantIsRefused() throws {
  let request = request(messages: [
    operatorText("Hi"), ModelMessage(role: .assistant, parts: [.text("The answer is")]),
  ])

  #expect(throws: AnthropicRequestError.endsWithAssistantMessage) {
    try AnthropicRequest.make(request, credential: fakeCredential(.apiKey))
  }
}

@Test(.timeLimit(.minutes(1))) func emptyOperatorRunAfterAssistantIsRefused() throws {
  let request = request(messages: [
    operatorText("Hi"), ModelMessage(role: .assistant, parts: [.text("Ans")]),
    ModelMessage(role: .operator_, parts: []),
  ])

  #expect(throws: AnthropicRequestError.endsWithAssistantMessage) {
    try AnthropicRequest.make(request, credential: fakeCredential(.apiKey))
  }
}

@Test(.timeLimit(.minutes(1))) func emptyHistoryIsRefused() throws {
  for messages in [[], [ModelMessage(role: .operator_, parts: [])]] {
    #expect(throws: AnthropicRequestError.noMessages) {
      try AnthropicRequest.make(request(messages: messages), credential: fakeCredential(.apiKey))
    }
  }
}

@Test(.timeLimit(.minutes(1))) func partInWrongRoleIsRefused() throws {
  let call = ToolCall(id: "toolu_1", name: "t", input: .object([:]))
  let fromOperator = request(messages: [ModelMessage(role: .operator_, parts: [.toolCall(call)])])
  let fromAssistant = request(messages: [
    operatorText("Hi"),
    ModelMessage(role: .assistant, parts: [.toolResult(id: "toolu_1", content: "ok", isError: false)]),
    operatorText("Again"),
  ])

  for request in [fromOperator, fromAssistant] {
    #expect(throws: AnthropicRequestError.misplacedPart) {
      try AnthropicRequest.make(request, credential: fakeCredential(.apiKey))
    }
  }
}

@Test(.timeLimit(.minutes(1))) func unsupportedSchemaKeywordIsFound() {
  func property(_ members: [String: JSONValue]) -> JSONValue {
    .object([
      "type": .string("object"), "additionalProperties": .bool(false), "required": .array([]),
      "properties": .object(["p": .object(members)]),
    ])
  }

  #expect(StrictSchema.unsupportedKeyword(in: property(["type": .string("integer")])) == nil)
  #expect(
    StrictSchema.unsupportedKeyword(in: property(["type": .string("integer"), "minimum": .integer(1)]))
      == "minimum")
  #expect(
    StrictSchema.unsupportedKeyword(in: property(["type": .string("string"), "oneOf": .array([])])) == "oneOf"
  )
  #expect(StrictSchema.unsupportedKeyword(in: .object(["type": .string("object")])) == "additionalProperties")
}

@Test(.timeLimit(.minutes(1))) func integerRangeMovesIntoWireDescription() throws {
  let tools = try body(of: request(tools: [tuneTool]))["tools"]

  #expect(
    tools?[0]?["input_schema"]?["properties"]?["limit"]
      == .object(["type": .string("integer"), "description": .string("Queued limit. Range: 1 to 50.")]))
  #expect(
    tools?[0]?["input_schema"]?["properties"]?["dryRun"] == tuneTool.inputSchema["properties"]?["dryRun"])
}

@Test(.timeLimit(.minutes(1))) func neutralSchemaKeepsIntegerRange() throws {
  _ = try AnthropicRequest.make(request(tools: [tuneTool]), credential: fakeCredential(.apiKey))

  #expect(
    tuneTool.inputSchema["properties"]?["limit"]
      == .object([
        "type": .string("integer"), "description": .string("Queued limit"), "minimum": .integer(1),
        "maximum": .integer(50),
      ]))
}

@Test(.timeLimit(.minutes(1))) func outOfRangeIntegerIsStillRefusedByValidate() {
  guard case .failure(let problem) = tuneTool.validate(.object(["limit": .integer(51)])) else {
    Issue.record("an out-of-range limit was accepted")
    return
  }
  #expect(problem.message == "limit must be between 1 and 50")
}

@Test(.timeLimit(.minutes(1))) func fallbackBlocksDroppedWithoutTheBeta() throws {
  let thinking = JSONValue.object([
    "type": .string("thinking"), "thinking": .string(""), "signature": .string("s"),
  ])
  let fallback = JSONValue.object([
    "type": .string("fallback"), "from": .object(["model": .string("claude-opus-5-6")]),
    "to": .object(["model": .string("claude-opus-5-5")]),
  ])
  let answer = textBlock("Done.")
  let assistant = ModelMessage(
    role: .assistant, parts: [.text("Done.")],
    providerContent: ["anthropic": .array([fallback, thinking, answer])])
  let history = [operatorText("Hi"), assistant, operatorText("Again")]

  let toHaiku = try body(of: request(model: "claude-haiku-5-5", messages: history))["messages"]?[1]?[
    "content"]
  let toOpus = try body(of: request(model: "claude-opus-5-6", messages: history))["messages"]?[1]?["content"]

  #expect(toHaiku == .array([thinking, answer]))
  #expect(toOpus == .array([fallback, thinking, answer]))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [Parameter.Kind.string(maxLength: 64), .boolean, .enumeration(["a", "b"])])
func supportedParameterKindsAreAccepted(kind: Parameter.Kind) throws {
  let tool = ToolDefinition(
    name: "t", description: "A tool.",
    parameters: [Parameter(name: "p", kind: kind, required: true, description: "P")],
    effect: .read, touchPossible: false)

  let tools = try body(of: request(tools: [tool]))["tools"]

  #expect(tools == .array([toolEntry(tool)]))
}

/// The API refuses an empty text block, which an operator or a model message can hold.
@Test(.timeLimit(.minutes(1))) func emptyTextPartsAreLeftOut() throws {
  let history = [
    ModelMessage(role: .operator_, parts: [.text(""), .text("Hi")]),
    ModelMessage(role: .assistant, parts: [.text(""), .text("Hello.")]),
    operatorText("Again"),
  ]

  let messages = try body(of: request(messages: history))["messages"]

  #expect(
    messages
      == .array([
        userText("Hi"), .object(["role": .string("assistant"), "content": .array([textBlock("Hello.")])]),
        userText("Again"),
      ]))
}

/// What the model wrote goes back as it wrote it, whitespace alone included, with the provider's own content or
/// without it.
@Test(.timeLimit(.minutes(1))) func whitespaceOnlyAssistantTextIsSentBackUnchanged() throws {
  let blocks = JSONValue.array([textBlock(" \n\t")])
  let history = [
    operatorText("Hi"),
    ModelMessage(role: .assistant, parts: [.text(" \n\t")], providerContent: ["anthropic": blocks]),
    operatorText("Again"),
    ModelMessage(role: .assistant, parts: [.text(" \n\t")]),
    operatorText("More"),
  ]

  let messages = try body(of: request(messages: history))["messages"]

  let reply = JSONValue.object(["role": .string("assistant"), "content": blocks])
  #expect(messages == .array([userText("Hi"), reply, userText("Again"), reply, userText("More")]))
}

/// A reply of nothing but a `fallback` block has nothing left to send to a model without the beta, and the API
/// refuses an empty assistant message, so it is left out and the operator messages around it go as one.
@Test(.timeLimit(.minutes(1))) func assistantMessageWithNothingLeftIsLeftOut() throws {
  let fallback = JSONValue.object([
    "type": .string("fallback"), "from": .object(["model": .string("claude-opus-5-6")]),
    "to": .object(["model": .string("claude-opus-5-5")]),
  ])
  let assistant = ModelMessage(
    role: .assistant, parts: [], providerContent: ["anthropic": .array([fallback])])
  let history = [operatorText("Hi"), assistant, operatorText("Again")]

  let toHaiku = try body(of: request(model: "claude-haiku-5-5", messages: history))["messages"]
  let toOpus = try body(of: request(model: "claude-opus-5-6", messages: history))["messages"]

  #expect(
    toHaiku
      == .array([
        .object(["role": .string("user"), "content": .array([textBlock("Hi"), textBlock("Again")])])
      ]))
  #expect(
    toOpus
      == .array([
        userText("Hi"), .object(["role": .string("assistant"), "content": .array([fallback])]),
        userText("Again"),
      ]))
}

/// Only headers known to hold nothing secret are shown; every other one, a proxy's credential among them, is not.
@Test(.timeLimit(.minutes(1))) func requestPartsShowOnlyKnownHeaders() {
  let secret = fakeValue()
  let parts = HTTPRequestParts(
    url: AnthropicRequest.endpoint,
    headers: [
      "x-api-key": secret, "proxy-authorization": "Basic \(secret)", "Authorization": "Bearer \(secret)",
      "anthropic-version": "2026-10-21", "Content-Type": "application/json", "accept": "text/event-stream",
      "anthropic-beta": "server-side-fallback-2026-07-01",
    ],
    body: Data())
  var dumped = ""
  dump(parts, to: &dumped)

  for text in ["\(parts)", String(reflecting: parts), dumped] {
    #expect(!text.contains(secret))
  }
  for shown in [
    "x-api-key: redacted", "proxy-authorization: redacted", "Authorization: redacted",
    "anthropic-version: 2026-10-21", "Content-Type: application/json", "accept: text/event-stream",
    "anthropic-beta: server-side-fallback-2026-07-01",
  ] {
    #expect("\(parts)".contains(shown), "\(shown)")
  }
}

@Test(.timeLimit(.minutes(1))) func requestPartsNeverShowCredential() throws {
  let secret = fakeValue()
  let parts = try AnthropicRequest.make(
    goldenRequest, credential: Credential(kind: .bearer(secret), source: "test"))
  var dumped = ""
  dump(parts, to: &dumped)

  for text in ["\(parts)", String(reflecting: parts), dumped] {
    #expect(!text.contains(secret))
  }
  #expect("\(parts)".contains("authorization: redacted"))
  #expect("\(parts)".contains("anthropic-beta: server-side-fallback-2026-07-01"))
  #expect(Mirror(reflecting: parts).children.isEmpty)
}

/// The golden request's body: compact JSON with sorted keys, checked by hand against the Messages API reference.
private let golden =
  #"{"fallbacks":"default","max_tokens":64000,"messages":["#
  + #"{"content":[{"text":"Cancel the running job.","type":"text"}],"role":"user"},"#
  + #"{"content":[{"text":"Looking.","type":"text"},"#
  + #"{"id":"toolu_1","input":{"state":"running"},"name":"list_jobs","type":"tool_use"},"#
  + #"{"id":"toolu_2","input":{"job_id":"job-7"},"name":"cancel_job","type":"tool_use"}],"role":"assistant"},"#
  + #"{"content":[{"content":"job-7","is_error":false,"tool_use_id":"toolu_1","type":"tool_result"},"#
  + #"{"content":"denied by rule","is_error":true,"tool_use_id":"toolu_2","type":"tool_result"}],"role":"user"}],"#
  + #""model":"claude-opus-5-6","output_config":{"effort":"medium"},"stream":true,"#
  + #""system":[{"cache_control":{"type":"ephemeral"},"text":"Answer questions about the fleet.","type":"text"}],"#
  + #""thinking":{"type":"adaptive"},"tool_choice":{"type":"auto"},"tools":["#
  + #"{"description":"Lists jobs in a state.","eager_input_streaming":true,"#
  + #""input_schema":{"additionalProperties":false,"#
  + #""properties":{"state":{"description":"Job state","enum":["queued","running"],"type":"string"}},"#
  + #""required":["state"],"type":"object"},"name":"list_jobs","strict":true},"#
  + #"{"description":"Cancels a job.","eager_input_streaming":true,"#
  + #""input_schema":{"additionalProperties":false,"#
  + #""properties":{"force":{"description":"Skip draining","type":"boolean"},"#
  + #""job_id":{"description":"The job","maxLength":64,"type":"string"}},"#
  + #""required":["job_id"],"type":"object"},"name":"cancel_job","strict":true}]}"#

private let goldenRequest = ModelRequest(
  system: "Answer questions about the fleet.",
  messages: [
    operatorText("Cancel the running job."),
    ModelMessage(
      role: .assistant,
      parts: [
        .text("Looking."),
        .toolCall(ToolCall(id: "toolu_1", name: "list_jobs", input: .object(["state": .string("running")]))),
        .toolCall(ToolCall(id: "toolu_2", name: "cancel_job", input: .object(["job_id": .string("job-7")]))),
      ]),
    ModelMessage(
      role: .operator_,
      parts: [
        .toolResult(id: "toolu_1", content: "job-7", isError: false),
        .toolResult(id: "toolu_2", content: "denied by rule", isError: true),
      ]),
  ],
  tools: [
    ToolDefinition(
      name: "list_jobs", description: "Lists jobs in a state.",
      parameters: [
        Parameter(
          name: "state", kind: .enumeration(["queued", "running"]), required: true, description: "Job state")
      ],
      effect: .read, touchPossible: false),
    ToolDefinition(
      name: "cancel_job", description: "Cancels a job.",
      parameters: [
        Parameter(name: "job_id", kind: .string(maxLength: 64), required: true, description: "The job"),
        Parameter(name: "force", kind: .boolean, required: false, description: "Skip draining"),
      ],
      effect: .signedChange, touchPossible: true),
  ],
  route: Route(name: "default", provider: "anthropic", model: "claude-opus-5-6", effort: "medium"))

private let tuneTool = ToolDefinition(
  name: "tune", description: "Tunes the queued limit.",
  parameters: [
    Parameter(name: "limit", kind: .integer(min: 1, max: 50), required: true, description: "Queued limit"),
    Parameter(name: "dryRun", kind: .boolean, required: false, description: "Only preview"),
  ],
  effect: .signedChange, touchPossible: false)

private enum FakeKind { case apiKey, bearer }

private func fakeValue() -> String { "fake-\(UUID().uuidString)" }

private func fakeCredential(_ kind: FakeKind) throws -> Credential {
  switch kind {
  case .apiKey: try Credential(kind: .apiKey(fakeValue()), source: "test")
  case .bearer: try Credential(kind: .bearer(fakeValue()), source: "test")
  }
}

private func request(
  model: String = "claude-opus-5-6", messages: [ModelMessage] = [operatorText("Hi")],
  tools: [ToolDefinition] = []
) -> ModelRequest {
  ModelRequest(
    system: "System.", messages: messages, tools: tools,
    route: Route(name: "default", provider: "anthropic", model: model, effort: "low"))
}

private func body(of request: ModelRequest) throws -> JSONValue {
  try body(of: AnthropicRequest.make(request, credential: fakeCredential(.apiKey)))
}

private func body(of parts: HTTPRequestParts) throws -> JSONValue {
  try JSONDecoder().decode(JSONValue.self, from: parts.body)
}

private func operatorText(_ text: String) -> ModelMessage {
  ModelMessage(role: .operator_, parts: [.text(text)])
}

private func textBlock(_ text: String) -> JSONValue {
  .object(["type": .string("text"), "text": .string(text)])
}

private func userText(_ text: String) -> JSONValue {
  .object(["role": .string("user"), "content": .array([textBlock(text)])])
}

private func toolResult(_ id: String, _ content: String, _ isError: Bool) -> JSONValue {
  .object([
    "type": .string("tool_result"), "tool_use_id": .string(id), "content": .string(content),
    "is_error": .bool(isError),
  ])
}

private func toolEntry(_ tool: ToolDefinition) -> JSONValue {
  .object([
    "name": .string(tool.name), "description": .string(tool.description), "input_schema": tool.inputSchema,
    "strict": .bool(true), "eager_input_streaming": .bool(true),
  ])
}

extension JSONValue {
  /// The element at `index` of an array; nil when there is none or the value is not an array.
  fileprivate subscript(index: Int) -> JSONValue? {
    guard case .array(let elements) = self, elements.indices.contains(index) else { return nil }
    return elements[index]
  }
}
