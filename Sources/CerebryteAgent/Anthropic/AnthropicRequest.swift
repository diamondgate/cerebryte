import Foundation

/// An HTTP request ready to send. Nothing that shows it, `description`, `debugDescription` or a mirror, contains
/// the value of a header other than those known to hold nothing secret, so neither the credential in its
/// `authorization` header nor one that any other header may carry.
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

  private static let shownHeaders: Set = ["anthropic-version", "anthropic-beta", "content-type", "accept"]

  public var description: String {
    let shown = headers.keys.sorted().map { name in
      "\(name): \(Self.shownHeaders.contains(name.lowercased()) ? headers[name] ?? "" : "redacted")"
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
  /// There is nothing to send: the API takes at least one message.
  case noMessages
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
  /// else; with no credential, for a transport that holds its own, there is no `authorization` header. Throws
  /// ``AnthropicRequestError``, or an `EncodingError` for a number JSON cannot hold.
  public static func make(
    _ request: ModelRequest, credential: Credential?, maxTokens: Int = 64_000
  ) throws -> HTTPRequestParts {
    let fallback = serverSideFallbackModels.contains(request.route.model)
    // Checked on what is sent, since an operator message with no parts adds nothing after the model's.
    let messages = try messages(request.messages, keepingFallbackBlocks: fallback)
    guard let last = messages.last else { throw AnthropicRequestError.noMessages }
    guard last["role"] != .string("assistant") else { throw AnthropicRequestError.endsWithAssistantMessage }
    var body: [String: JSONValue] = [
      "model": .string(request.route.model),
      "max_tokens": .integer(Int64(maxTokens)),
      "stream": .bool(true),
      "thinking": .object(["type": .string("adaptive")]),
      "output_config": .object(["effort": .string(request.route.effort)]),
      "system": .array([
        .object([
          "type": .string("text"), "text": .string(request.system),
          "cache_control": .object(["type": .string("ephemeral")]),
        ])
      ]),
      "messages": .array(messages),
    ]
    var headers = [
      "anthropic-version": "2026-10-21",
      "content-type": "application/json",
      "accept": "text/event-stream",
    ]
    // Both kinds go here: the API takes a developer key as a bearer token, and `x-api-key` is its legacy header.
    if let credential { headers["authorization"] = "Bearer \(credential.kind.value)" }
    // A request with no tools, such as the one for a conversation's title, sends neither key.
    if !request.tools.isEmpty {
      body["tools"] = .array(try request.tools.map(tool))
      body["tool_choice"] = .object(["type": .string("auto")])
    }
    if fallback {
      body["fallbacks"] = .string("default")
      headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
    }
    return HTTPRequestParts(url: endpoint, headers: headers, body: try JSONValue.object(body).encoded())
  }

  private static func tool(_ definition: ToolDefinition) throws -> JSONValue {
    let schema = wireSchema(of: definition)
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

  /// The tool's input schema with each integer's range moved into its description: strict tool use answers
  /// `minimum` and `maximum` with a 400 error. `ToolDefinition.validate` still enforces the range.
  private static func wireSchema(of definition: ToolDefinition) -> JSONValue {
    guard case .object(var schema) = definition.inputSchema,
      case .object(var properties) = schema["properties"]
    else { return definition.inputSchema }
    for parameter in definition.parameters {
      guard case .integer(let min, let max) = parameter.kind,
        case .object(var property) = properties[parameter.name]
      else { continue }
      property["minimum"] = nil
      property["maximum"] = nil
      property["description"] = .string(appending("Range: \(min) to \(max).", to: parameter.description))
      properties[parameter.name] = .object(property)
    }
    schema["properties"] = .object(properties)
    return .object(schema)
  }

  private static func appending(_ sentence: String, to description: String) -> String {
    guard let last = description.last else { return sentence }
    return description + (".!?".contains(last) ? " " : ". ") + sentence
  }

  /// A run of operator messages is sent as one user message, its tool results first: the API refuses a user
  /// message with text before a tool result. Empty text, which the API refuses too, is left out, and so is an
  /// assistant message with nothing left to send, which joins the operator messages around it into one run.
  private static func messages(
    _ messages: [ModelMessage], keepingFallbackBlocks: Bool
  ) throws -> [JSONValue] {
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
          case .text(let text): if !text.isEmpty { texts.append(textBlock(text)) }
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
        let content = try assistantContent(message, keepingFallbackBlocks: keepingFallbackBlocks)
        guard content != .array([]) else { continue }
        endOperatorRun()
        encoded.append(.object(["role": .string("assistant"), "content": content]))
      }
    }
    endOperatorRun()
    return encoded
  }

  /// The provider's own content when there is some, so that blocks such as signed thinking go back unchanged.
  /// The exception is a `fallback` block, which the API accepts only with a server-side fallback beta ("Send the
  /// turn back", build-with-claude/refusals-and-fallback/server-side-fallback/responses): a request without the
  /// beta, such as one to a model without server-side fallback, leaves it out.
  private static func assistantContent(
    _ message: ModelMessage, keepingFallbackBlocks: Bool
  ) throws -> JSONValue {
    if let content = message.providerContent[providerID] {
      guard !keepingFallbackBlocks, case .array(let blocks) = content else { return content }
      return .array(blocks.filter { $0["type"] != .string("fallback") })
    }
    return .array(
      try message.parts.compactMap { part in
        switch part {
        // Only truly empty text is skipped. Whitespace alone is the model's own, and a request that changes an
        // earlier message fails the prefix check on the thinking after it (build-with-claude/preserved-thinking).
        case .text(let text): return text.isEmpty ? nil : textBlock(text)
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
/// answers with a 400 error; the encoder moves an integer's range into its description first. `maxLength` is
/// accepted but not enforced by the API, so the client checks it.
enum StrictSchema {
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
