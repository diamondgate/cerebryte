import Foundation

/// An HTTP request ready to send. Nothing that shows it, `description`, `debugDescription` or a mirror, contains
/// the credential in its `authorization` header.
public struct HTTPRequestParts: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public var url: URL
  public var headers: [String: String]
  public var body: Data

  public init(url: URL, headers: [String: String], body: Data) {
    self.url = url
    self.headers = headers
    self.body = body
  }

  public var description: String {
    let shown = headers.keys.sorted().map { name in
      "\(name): \(name.lowercased() == "authorization" ? "redacted" : headers[name] ?? "")"
    }
    return "POST \(url.absoluteString), headers: \(shown.joined(separator: ", ")), body: \(body.count) bytes"
  }

  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Why a request could not be put in the Messages API's form.
public enum AnthropicRequestError: Error, Equatable {
  /// A tool's input schema uses a keyword outside the JSON Schema that strict tool use takes, which the API
  /// would refuse.
  case unsupportedSchemaKeyword(tool: String, keyword: String)
  /// The last message is the model's own: the API reads that as a prefill, which current models refuse.
  case endsWithAssistantMessage
  /// A tool call from the operator, or a tool result from the model.
  case misplacedPart
}

/// Requests to the Anthropic Messages API.
public enum AnthropicRequest {
  public static let endpoint: URL = {
    guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
      preconditionFailure("the endpoint is a valid URL")
    }
    return url
  }()

  static let providerID = "anthropic"

  /// The models whose "supportedModels" the server-side fallback page lists
  /// (https://platform.claude.com/docs/en/build-with-claude/refusals-and-fallback/server-side-fallback, retrieved
  /// 2026-12-21). Any other model is sent neither `fallbacks` nor its beta header.
  static let serverSideFallbackModels: Set<String> = [
    "claude-fable-5-2", "claude-mythos-5-2", "claude-fable-5-1", "claude-mythos-5-1", "claude-fable-5",
    "claude-opus-5-6", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-6", "claude-sonnet-5-5",
  ]

  /// The streaming request for `request`. The credential's value goes in the `authorization` header and nowhere
  /// else. Throws ``AnthropicRequestError``, or an `EncodingError` for a number JSON cannot hold.
  public static func make(
    _ request: ModelRequest, credential: Credential, maxTokens: Int = 64_000
  ) throws -> HTTPRequestParts {
    guard request.messages.last?.role != .assistant else {
      throw AnthropicRequestError.endsWithAssistantMessage
    }
    let fallback = serverSideFallbackModels.contains(request.route.model)
    var body: [String: JSONValue] = [
      "model": .string(request.route.model),
      "max_tokens": .integer(Int64(maxTokens)),
      "stream": .bool(true),
      "thinking": .object(["type": .string("adaptive")]),
      "output_config": .object(["effort": .string(request.route.effort)]),
      "tools": .array(try request.tools.map(tool)),
      "tool_choice": .object(["type": .string("auto")]),
      "system": .array([
        .object([
          "type": .string("text"), "text": .string(request.system),
          "cache_control": .object(["type": .string("ephemeral")]),
        ])
      ]),
      "messages": .array(try messages(request.messages)),
    ]
    var headers = [
      "anthropic-version": "2023-06-01",
      "content-type": "application/json",
      "accept": "text/event-stream",
      // Both kinds go here: the API takes a developer key as a bearer token, and `x-api-key` is its legacy header.
      "authorization": "Bearer \(credential.kind.value)",
    ]
    if fallback {
      body["fallbacks"] = .string("default")
      headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
    }
    return HTTPRequestParts(url: endpoint, headers: headers, body: try JSONValue.object(body).encoded())
  }

  private static func tool(_ definition: ToolDefinition) throws -> JSONValue {
    let schema = definition.inputSchema
    if let keyword = StrictSchema.unsupportedKeyword(in: schema) {
      throw AnthropicRequestError.unsupportedSchemaKeyword(tool: definition.name, keyword: keyword)
    }
    return .object([
      "name": .string(definition.name),
      "description": .string(definition.description),
      "input_schema": schema,
      "strict": .bool(true),
      "eager_input_streaming": .bool(true),
    ])
  }

  /// A run of operator messages is sent as one user message, its tool results first: the API refuses a user
  /// message with text before a tool result.
  private static func messages(_ messages: [ModelMessage]) throws -> [JSONValue] {
    var encoded: [JSONValue] = []
    var results: [JSONValue] = []
    var texts: [JSONValue] = []
    func endOperatorRun() {
      guard !results.isEmpty || !texts.isEmpty else { return }
      encoded.append(.object(["role": .string("user"), "content": .array(results + texts)]))
      results = []
      texts = []
    }
    for message in messages {
      switch message.role {
      case .operator_:
        for part in message.parts {
          switch part {
          case .text(let text): texts.append(textBlock(text))
          case .toolResult(let id, let content, let isError):
            results.append(
              .object([
                "type": .string("tool_result"), "tool_use_id": .string(id), "content": .string(content),
                "is_error": .bool(isError),
              ]))
          case .toolCall: throw AnthropicRequestError.misplacedPart
          }
        }
      case .assistant:
        endOperatorRun()
        encoded.append(.object(["role": .string("assistant"), "content": try assistantContent(message)]))
      }
    }
    endOperatorRun()
    return encoded
  }

  /// The provider's own content when there is some, so that blocks such as signed thinking go back unchanged.
  private static func assistantContent(_ message: ModelMessage) throws -> JSONValue {
    if let content = message.providerContent[providerID] { return content }
    return .array(
      try message.parts.map { part in
        switch part {
        case .text(let text): return textBlock(text)
        case .toolCall(let call):
          return .object([
            "type": .string("tool_use"), "id": .string(call.id), "name": .string(call.name),
            "input": call.input,
          ])
        case .toolResult: throw AnthropicRequestError.misplacedPart
        }
      })
  }

  private static func textBlock(_ text: String) -> JSONValue {
    .object(["type": .string("text"), "text": .string(text)])
  }
}

/// The part of the JSON Schema subset that strict tool use supports which tool schemas here use
/// (https://platform.claude.com/docs/en/build-with-claude/structured-outputs/schema-rules, retrieved 2026-12-21).
/// Every other keyword is refused, among them the numeric constraints `minimum` and `maximum`, which the API
/// answers with a 400 error. `maxLength` is accepted but not enforced by the API, so the client checks it.
private enum StrictSchema {
  private static let types: Set = ["object", "array", "string", "integer", "number", "boolean", "null"]

  /// The first keyword, in sorted order and depth first, that the API would refuse; nil when there is none.
  static func unsupportedKeyword(in schema: JSONValue) -> String? {
    guard case .object(let members) = schema else { return "schema" }
    if members["type"] == .string("object"), members["additionalProperties"] == nil {
      return "additionalProperties"
    }
    for (keyword, value) in members.sorted(by: { $0.key < $1.key }) {
      if let refused = unsupported(keyword, value) { return refused }
    }
    return nil
  }

  private static func unsupported(_ keyword: String, _ value: JSONValue) -> String? {
    switch (keyword, value) {
    case ("type", .string(let type)) where types.contains(type): nil
    case ("description", .string), ("maxLength", .integer): nil
    case ("additionalProperties", .bool(false)): nil
    case ("required", .array(let names)) where names.allSatisfy(isString): nil
    case ("enum", .array(let values)) where values.allSatisfy(isScalar): nil
    case ("properties", .object(let properties)):
      properties.sorted(by: { $0.key < $1.key }).lazy.compactMap { unsupportedKeyword(in: $0.value) }.first
    default: keyword
    }
  }

  private static func isString(_ value: JSONValue) -> Bool {
    if case .string = value { true } else { false }
  }

  /// Enum values may be strings, numbers, booleans or nulls only.
  private static func isScalar(_ value: JSONValue) -> Bool {
    switch value {
    case .string, .integer, .number, .bool, .null: true
    case .array, .object: false
    }
  }
}
