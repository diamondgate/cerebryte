import CerebryteProtocol
import Foundation

/// A provider request the gateway may send on a route: its body exactly as received, and the version and betas it
/// names, each one the route allows. Only ``checking(_:on:version:betas:)`` makes one, so nothing is sent unchecked,
/// and nothing of the body is ever rewritten: the bytes sent are the bytes received.
public struct ProviderRequest: Equatable, Sendable {
  public let route: ModelRoute
  public let body: Data
  /// The `anthropic-version` the request names.
  public let version: String
  /// The `anthropic-beta` values the request names, in the order named; empty for none.
  public let betas: [String]

  /// The request `body` is, when it is one the route's dialect allows on `route`, naming `version` and `betas`
  /// (docs/spec/gateway.md, "The provider request"): deny by default, refused for the first rule it breaks.
  public static func checking(
    _ body: Data, on route: ModelRoute, version: String, betas: [String]
  ) throws(ProviderBodyRefusal) -> ProviderRequest {
    let value: StrictJSONValue
    do {
      value = try StrictJSONBody.parse(body)
    } catch {
      throw ProviderBodyRefusal(error.rawValue)
    }
    guard case .object(let members) = value else { throw ProviderBodyRefusal("malformed_body") }
    guard route.versions.contains(version) else { throw ProviderBodyRefusal("version_not_allowed") }
    guard betas.allSatisfy(route.betas.contains) else { throw ProviderBodyRefusal("beta_not_allowed") }
    switch route.dialect {
    case .anthropicMessages: try AnthropicMessages.check(members, on: route)
    }
    return ProviderRequest(route: route, body: body, version: version, betas: betas)
  }

  private init(route: ModelRoute, body: Data, version: String, betas: [String]) {
    self.route = route
    self.body = body
    self.version = version
    self.betas = betas
  }
}

/// Why a provider request was refused: 400 `invalid_body`, with ``detail`` a stable token naming the rule, followed
/// for some rules by the name it found, when that name is a token of at most 64 bytes without `*`.
public struct ProviderBodyRefusal: Error, Equatable, Sendable {
  public let detail: String

  /// The longest name a detail repeats.
  static let longestEchoedName = 64

  init(_ detail: String) { self.detail = detail }

  /// `word`, then `name` when it may be repeated: a token, as a route's name is, of at most
  /// ``longestEchoedName`` bytes. Anything else, or no name, is `word` alone.
  init(_ word: String, naming name: String?) {
    guard let name, name.utf8.count <= Self.longestEchoedName, Token.isValid(name), !name.contains("*") else {
      self.init(word)
      return
    }
    self.init("\(word) \(name)")
  }
}

/// The rules of an `anthropic-messages` request (docs/spec/gateway.md, "The provider request"): only the members,
/// content blocks and tools a client sends are allowed, each in the forms allowed, and every other one is refused.
/// The provider's own blocks in an assistant turn are taken as they are, by their type alone, so a history the
/// provider wrote goes back to it unchanged.
enum AnthropicMessages {
  private static let members: Set = [
    "model", "max_tokens", "stream", "thinking", "output_config", "system", "messages", "tools",
    "tool_choice",
    "fallbacks",
  ]
  private static let assistantBlocks: Set = ["text", "thinking", "redacted_thinking", "tool_use"]

  static func check(_ members: [StrictJSONMember], on route: ModelRoute) throws(ProviderBodyRefusal) {
    for member in members where !Self.members.contains(member.name) {
      throw ProviderBodyRefusal("unknown_member", naming: member.name)
    }
    let body = Object(members)
    if let fallbacks = body["fallbacks"] {
      guard route.fallbacks else { throw ProviderBodyRefusal("fallbacks_not_allowed") }
      guard fallbacks == .string("default") else { throw invalid("fallbacks") }
    }
    guard let model = body["model"] else { throw missing("model") }
    guard model == .string(route.model) else { throw ProviderBodyRefusal("model_not_route") }
    guard body["stream"] == .bool(true) else { throw ProviderBodyRefusal("stream_required") }
    try checkMaxTokens(body["max_tokens"], cap: route.maxTokens)
    if let thinking = body["thinking"] {
      guard Object(thinking)?.isExactly(["type": .string("adaptive")]) == true else {
        throw invalid("thinking")
      }
    }
    if let output = body["output_config"] {
      guard let config = Object(output), config.names == ["effort"], let effort = config["effort"]?.string,
        Token.isValid(effort)
      else { throw invalid("output_config") }
    }
    if let choice = body["tool_choice"] {
      guard Object(choice)?.isExactly(["type": .string("auto")]) == true else { throw invalid("tool_choice") }
    }
    if let system = body["system"] {
      switch system {
      case .string: break
      case .array(let blocks): for block in blocks { try checkText(block) }
      default: throw invalid("system")
      }
    }
    if let tools = body["tools"] {
      guard case .array(let tools) = tools else { throw invalid("tools") }
      for tool in tools { try checkTool(tool) }
    }
    guard let messages = body["messages"] else { throw missing("messages") }
    guard case .array(let messages) = messages else { throw invalid("messages") }
    for message in messages { try checkMessage(message, fallbacks: route.fallbacks) }
  }

  /// An integer from 1 to `cap`.
  private static func checkMaxTokens(_ value: StrictJSONValue?, cap: Int64) throws(ProviderBodyRefusal) {
    guard let value else { throw missing("max_tokens") }
    guard case .number(let text) = value, !text.contains(where: { ".eE".contains($0) }) else {
      throw invalid("max_tokens")
    }
    guard let tokens = Int64(text), (1...cap).contains(tokens) else {
      throw ProviderBodyRefusal("max_tokens_out_of_range")
    }
  }

  /// A client tool: exactly a name, a description and an input schema, and `strict` and `eager_input_streaming`
  /// if it likes. One with a `type` is one the provider runs, and is refused.
  private static func checkTool(_ value: StrictJSONValue) throws(ProviderBodyRefusal) {
    guard let tool = Object(value) else { throw ProviderBodyRefusal("invalid_tool") }
    if let type = tool["type"] { throw ProviderBodyRefusal("unsupported_tool", naming: type.string) }
    guard tool.names.isSuperset(of: ["name", "description", "input_schema"]),
      tool.names.isSubset(of: ["name", "description", "input_schema", "strict", "eager_input_streaming"]),
      tool["name"]?.string != nil, tool["description"]?.string != nil, tool["input_schema"]?.isObject == true,
      tool["strict"]?.isBool ?? true, tool["eager_input_streaming"]?.isBool ?? true
    else { throw ProviderBodyRefusal("invalid_tool") }
  }

  /// A turn: exactly a role, `user` or `assistant`, and its content, a string or an array of the role's blocks.
  private static func checkMessage(_ value: StrictJSONValue, fallbacks: Bool) throws(ProviderBodyRefusal) {
    guard let message = Object(value), message.names == ["role", "content"],
      let role = message["role"]?.string, ["user", "assistant"].contains(role),
      let content = message["content"]
    else { throw ProviderBodyRefusal("invalid_message") }
    switch content {
    case .string: return
    case .array(let blocks) where role == "user": for block in blocks { try checkUserBlock(block) }
    case .array(let blocks):
      let allowed = fallbacks ? assistantBlocks.union(["fallback"]) : assistantBlocks
      for block in blocks {
        let type = Object(block)?["type"]?.string
        guard let type, allowed.contains(type) else {
          throw ProviderBodyRefusal("unsupported_content", naming: type)
        }
      }
    default: throw ProviderBodyRefusal("invalid_message")
    }
  }

  /// A block of a user turn: text, or a tool's result, whose content is a string or text blocks.
  private static func checkUserBlock(_ value: StrictJSONValue) throws(ProviderBodyRefusal) {
    guard let block = Object(value), block["type"]?.string == "tool_result" else {
      try checkText(value)
      return
    }
    guard block.names.isSuperset(of: ["type", "tool_use_id", "content"]),
      block.names.isSubset(of: ["type", "tool_use_id", "content", "is_error", "cache_control"]),
      block["tool_use_id"]?.string != nil, block["is_error"]?.isBool ?? true
    else { throw ProviderBodyRefusal("invalid_content", naming: "tool_result") }
    switch block["content"] {
    case .string: break
    case .array(let blocks): for text in blocks { try checkText(text) }
    default: throw ProviderBodyRefusal("invalid_content", naming: "tool_result")
    }
    try checkCacheControl(block["cache_control"])
  }

  /// A text block: exactly its type and text, and a `cache_control` if it likes.
  private static func checkText(_ value: StrictJSONValue) throws(ProviderBodyRefusal) {
    let block = Object(value)
    let type = block?["type"]?.string
    guard let block, type == "text" else { throw ProviderBodyRefusal("unsupported_content", naming: type) }
    guard block.names.isSuperset(of: ["type", "text"]),
      block.names.isSubset(of: ["type", "text", "cache_control"]),
      block["text"]?.string != nil
    else { throw ProviderBodyRefusal("invalid_content", naming: "text") }
    try checkCacheControl(block["cache_control"])
  }

  /// None, or `{"type": "ephemeral"}` with a `ttl` of `5m` or `1h` if it likes.
  private static func checkCacheControl(_ value: StrictJSONValue?) throws(ProviderBodyRefusal) {
    guard let value else { return }
    guard let control = Object(value), control["type"] == .string("ephemeral"),
      control.names.isSubset(of: ["type", "ttl"]),
      control["ttl"].map({ $0 == .string("5m") || $0 == .string("1h") }) ?? true
    else { throw ProviderBodyRefusal("invalid_cache_control") }
  }

  private static func missing(_ name: String) -> ProviderBodyRefusal {
    ProviderBodyRefusal("missing_member", naming: name)
  }

  private static func invalid(_ name: String) -> ProviderBodyRefusal {
    ProviderBodyRefusal("invalid_member", naming: name)
  }
}

/// A JSON object's members by name; each name is there once, as the strict parse refuses a second.
private struct Object {
  private let members: [String: StrictJSONValue]

  init(_ members: [StrictJSONMember]) {
    self.members = Dictionary(members.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
  }

  init?(_ value: StrictJSONValue) {
    guard case .object(let members) = value else { return nil }
    self.init(members)
  }

  var names: Set<String> { Set(members.keys) }

  subscript(name: String) -> StrictJSONValue? { members[name] }

  /// Whether the object has exactly these members, of these values.
  func isExactly(_ expected: [String: StrictJSONValue]) -> Bool { members == expected }
}

extension StrictJSONValue {
  fileprivate var string: String? {
    guard case .string(let string) = self else { return nil }
    return string
  }

  fileprivate var isObject: Bool {
    guard case .object = self else { return false }
    return true
  }

  fileprivate var isBool: Bool {
    guard case .bool = self else { return false }
    return true
  }
}
