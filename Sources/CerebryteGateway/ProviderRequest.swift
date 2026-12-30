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
    let value: StrictJSONView
    do {
      value = try StrictJSONBody.view(body)
    } catch {
      throw ProviderBodyRefusal(ProviderBodyRefusal.Rule(error))
    }
    guard value.kind == .object else { throw ProviderBodyRefusal(.malformedBody) }
    guard route.versions.contains(where: { $0.utf8.elementsEqual(version.utf8) }) else {
      throw ProviderBodyRefusal(.versionNotAllowed)
    }
    guard betas.allSatisfy({ beta in route.betas.contains { $0.utf8.elementsEqual(beta.utf8) } }) else {
      throw ProviderBodyRefusal(.betaNotAllowed)
    }
    switch route.dialect {
    case .anthropicMessages: try AnthropicMessages.check(value, on: route)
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

/// Why a provider request was refused: 400 `invalid_body`, with ``detail`` the token of the rule it breaks, followed
/// for some rules by the name it found, when that name is 1 to 64 bytes of `[A-Za-z0-9_.-]`.
public struct ProviderBodyRefusal: Error, Equatable, Sendable {
  public let detail: String

  /// The rules a request is refused for, by the token a detail begins with (docs/spec/gateway.md, "The provider
  /// request", whose table of details a test holds equal to these).
  public enum Rule: String, CaseIterable, Sendable {
    case malformedBody = "malformed_body"
    case duplicateMemberName = "duplicate_member_name"
    case nonASCIIMemberName = "non_ascii_member_name"
    case controlMemberName = "control_member_name"
    case versionNotAllowed = "version_not_allowed"
    case betaNotAllowed = "beta_not_allowed"
    case unknownMember = "unknown_member"
    case fallbacksNotAllowed = "fallbacks_not_allowed"
    case missingMember = "missing_member"
    case invalidMember = "invalid_member"
    case modelNotRoute = "model_not_route"
    case streamRequired = "stream_required"
    case maxTokensOutOfRange = "max_tokens_out_of_range"
    case effortNotAllowed = "effort_not_allowed"
    case invalidTool = "invalid_tool"
    case unsupportedTool = "unsupported_tool"
    case invalidMessage = "invalid_message"
    case unsupportedContent = "unsupported_content"
    case invalidContent = "invalid_content"
    case invalidCacheControl = "invalid_cache_control"

    /// The rule of a body the strict scan refused.
    init(_ error: StrictJSONViewError) {
      switch error {
      case .malformedBody: self = .malformedBody
      case .duplicateMemberName: self = .duplicateMemberName
      case .nonASCIIMemberName: self = .nonASCIIMemberName
      case .controlInMemberName: self = .controlMemberName
      }
    }
  }

  /// The longest name a detail repeats.
  static let longestEchoedName = 64

  init(_ rule: Rule) { self.init(detail: rule.rawValue) }

  private init(detail: String) { self.detail = detail }

  /// `rule`'s token, then `name` when it may be repeated: 1 to ``longestEchoedName`` bytes of ASCII letters, digits,
  /// `_`, `.` and `-`, as the provider's block and tool types are, so a detail carries no character a client could
  /// take for markup or a quote. Anything else, or no name, is the token alone.
  init(_ rule: Rule, naming name: String?) {
    guard let name, (1...Self.longestEchoedName).contains(name.utf8.count),
      name.utf8.allSatisfy(Self.isRepeated)
    else {
      self.init(rule)
      return
    }
    self.init(detail: "\(rule.rawValue) \(name)")
  }

  /// Whether a name's `byte` may be repeated in a detail: one of `[A-Za-z0-9_.-]`.
  private static func isRepeated(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
      UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "-"):
      true
    default: false
    }
  }
}

/// The rules of an `anthropic-messages` request (docs/spec/gateway.md, "The provider request"): only the members,
/// content blocks and tools a client sends are allowed, each in the forms allowed, and every other one is refused.
/// The provider's own blocks in an assistant turn are taken as they are, by their type alone, so a history the
/// provider wrote goes back to it unchanged. Every value is compared byte for byte, and read where it stands: what
/// the rules do not read, a tool's schema or a tool call's input, is scanned and never held.
enum AnthropicMessages {
  private static let members: Set = [
    "model", "max_tokens", "stream", "thinking", "output_config", "system", "messages", "tools",
    "tool_choice",
    "fallbacks",
  ]
  private static let assistantBlocks = ["text", "thinking", "redacted_thinking", "tool_use"]

  static func check(_ value: StrictJSONView, on route: ModelRoute) throws(ProviderBodyRefusal) {
    var body: [String: StrictJSONView] = [:]
    for (name, member) in value.members {
      let name = name.map { String(decoding: $0, as: UTF8.self) }
      guard let name, Self.members.contains(name) else {
        throw ProviderBodyRefusal(.unknownMember, naming: name)
      }
      body[name] = member
    }
    if let fallbacks = body["fallbacks"] {
      guard route.fallbacks else { throw ProviderBodyRefusal(.fallbacksNotAllowed) }
      guard fallbacks.isString("default") else { throw invalid("fallbacks") }
    }
    guard let model = body["model"] else { throw missing("model") }
    guard model.isString(route.model) else { throw ProviderBodyRefusal(.modelNotRoute) }
    guard body["stream"]?.bool == true else { throw ProviderBodyRefusal(.streamRequired) }
    try checkMaxTokens(body["max_tokens"], cap: route.maxTokens)
    if let thinking = body["thinking"] {
      guard Object(thinking, allowing: ["type"])?.isExactly(["type": "adaptive"]) == true else {
        throw invalid("thinking")
      }
    }
    if let output = body["output_config"] {
      guard let config = Object(output, allowing: ["effort"]), config.has(exactly: ["effort"]),
        let effort = config["effort"], effort.kind == .string
      else { throw invalid("output_config") }
      guard route.efforts.contains(where: effort.isString) else {
        throw ProviderBodyRefusal(.effortNotAllowed)
      }
    }
    if let choice = body["tool_choice"] {
      guard Object(choice, allowing: ["type"])?.isExactly(["type": "auto"]) == true else {
        throw invalid("tool_choice")
      }
    }
    if let system = body["system"] {
      switch system.kind {
      case .string: break
      case .array: for block in system.elements { try checkText(block) }
      default: throw invalid("system")
      }
    }
    if let tools = body["tools"] {
      guard tools.kind == .array else { throw invalid("tools") }
      for tool in tools.elements { try checkTool(tool) }
    }
    guard let messages = body["messages"] else { throw missing("messages") }
    guard messages.kind == .array else { throw invalid("messages") }
    for message in messages.elements { try checkMessage(message, fallbacks: route.fallbacks) }
  }

  /// An integer from 1 to `cap`.
  private static func checkMaxTokens(_ value: StrictJSONView?, cap: Int64) throws(ProviderBodyRefusal) {
    guard let value else { throw missing("max_tokens") }
    guard let text = value.number, !text.contains(where: { ".eE".contains($0) }) else {
      throw invalid("max_tokens")
    }
    guard let tokens = Int64(text), (1...cap).contains(tokens) else {
      throw ProviderBodyRefusal(.maxTokensOutOfRange)
    }
  }

  /// A client tool: exactly a name, a description and an input schema, and `strict` and `eager_input_streaming`
  /// if it likes. One with a `type` is one the provider runs, and is refused. The schema is the client's, and is
  /// not read.
  private static func checkTool(_ value: StrictJSONView) throws(ProviderBodyRefusal) {
    let members: Set = ["name", "description", "input_schema", "strict", "eager_input_streaming"]
    guard let tool = Object(value, allowing: members.union(["type"])) else {
      throw ProviderBodyRefusal(.invalidTool)
    }
    if let type = tool["type"] { throw ProviderBodyRefusal(.unsupportedTool, naming: type.text) }
    guard
      tool.has(["name", "description", "input_schema"], optionally: ["strict", "eager_input_streaming"]),
      tool["name"]?.kind == .string, tool["description"]?.kind == .string,
      tool["input_schema"]?.kind == .object, tool["strict"].map({ $0.kind == .bool }) ?? true,
      tool["eager_input_streaming"].map({ $0.kind == .bool }) ?? true
    else { throw ProviderBodyRefusal(.invalidTool) }
  }

  /// A turn: exactly a role, `user` or `assistant`, and its content, a string or an array of the role's blocks.
  private static func checkMessage(_ value: StrictJSONView, fallbacks: Bool) throws(ProviderBodyRefusal) {
    guard let message = Object(value, allowing: ["role", "content"]),
      message.has(exactly: ["role", "content"]),
      let role = message["role"], role.isString("user") || role.isString("assistant"),
      let content = message["content"]
    else { throw ProviderBodyRefusal(.invalidMessage) }
    switch content.kind {
    case .string: return
    case .array where role.isString("user"): for block in content.elements { try checkUserBlock(block) }
    case .array:
      let allowed = fallbacks ? assistantBlocks + ["fallback"] : assistantBlocks
      for block in content.elements {
        let type = Object(block, allowing: ["type"])?["type"]
        guard let type, allowed.contains(where: type.isString) else {
          throw ProviderBodyRefusal(.unsupportedContent, naming: type?.text)
        }
      }
    default: throw ProviderBodyRefusal(.invalidMessage)
    }
  }

  /// A block of a user turn: text, or a tool's result, whose content is a string or text blocks.
  private static func checkUserBlock(_ value: StrictJSONView) throws(ProviderBodyRefusal) {
    let members: Set = ["type", "tool_use_id", "content", "is_error", "cache_control", "text"]
    guard let block = Object(value, allowing: members), block["type"]?.isString("tool_result") == true else {
      try checkText(value)
      return
    }
    guard block.has(["type", "tool_use_id", "content"], optionally: ["is_error", "cache_control"]),
      block["tool_use_id"]?.kind == .string, block["is_error"].map({ $0.kind == .bool }) ?? true,
      let content = block["content"], content.kind == .string || content.kind == .array
    else { throw ProviderBodyRefusal(.invalidContent, naming: "tool_result") }
    for text in content.elements { try checkText(text) }
    try checkCacheControl(block["cache_control"])
  }

  /// A text block: exactly its type and text, and a `cache_control` if it likes.
  private static func checkText(_ value: StrictJSONView) throws(ProviderBodyRefusal) {
    let block = Object(value, allowing: ["type", "text", "cache_control"])
    let type = block?["type"]
    guard let block, let type, type.isString("text") else {
      throw ProviderBodyRefusal(.unsupportedContent, naming: type?.text)
    }
    guard block.has(["type", "text"], optionally: ["cache_control"]), block["text"]?.kind == .string else {
      throw ProviderBodyRefusal(.invalidContent, naming: "text")
    }
    try checkCacheControl(block["cache_control"])
  }

  /// None, or `{"type": "ephemeral"}` with a `ttl` of `5m` or `1h` if it likes.
  private static func checkCacheControl(_ value: StrictJSONView?) throws(ProviderBodyRefusal) {
    guard let value else { return }
    guard let control = Object(value, allowing: ["type", "ttl"]), control.has(["type"], optionally: ["ttl"]),
      control["type"]?.isString("ephemeral") == true,
      control["ttl"].map({ $0.isString("5m") || $0.isString("1h") }) ?? true
    else { throw ProviderBodyRefusal(.invalidCacheControl) }
  }

  private static func missing(_ name: String) -> ProviderBodyRefusal {
    ProviderBodyRefusal(.missingMember, naming: name)
  }

  private static func invalid(_ name: String) -> ProviderBodyRefusal {
    ProviderBodyRefusal(.invalidMember, naming: name)
  }
}

/// An object's members of the names `allowed`, by name, read in one pass: nil for any other value. A member of
/// another name is noted but not kept, so no object costs more to hold than its allowed members. Each name is there
/// once, as the scan refuses a second.
private struct Object {
  private let members: [String: StrictJSONView]
  /// Whether the object has a member of a name not allowed.
  private let hasOthers: Bool

  init?(_ value: StrictJSONView, allowing allowed: Set<String>) {
    guard value.kind == .object else { return nil }
    var members: [String: StrictJSONView] = [:]
    var hasOthers = false
    for (name, member) in value.members {
      let name = name.map { String(decoding: $0, as: UTF8.self) }
      if let name, allowed.contains(name) { members[name] = member } else { hasOthers = true }
    }
    self.members = members
    self.hasOthers = hasOthers
  }

  subscript(name: String) -> StrictJSONView? { members[name] }

  /// Whether its members are exactly these.
  func has(exactly expected: Set<String>) -> Bool { has(expected) }

  /// Whether its members are all of `required` and none but those and `optional`.
  func has(_ required: Set<String>, optionally optional: Set<String> = []) -> Bool {
    let names = Set(members.keys)
    return !hasOthers && names.isSuperset(of: required) && names.isSubset(of: required.union(optional))
  }

  /// Whether its members are exactly these, each the string given, byte for byte.
  func isExactly(_ expected: [String: String]) -> Bool {
    has(exactly: Set(expected.keys)) && expected.allSatisfy { members[$0.key]?.isString($0.value) == true }
  }
}

extension StrictJSONView {
  /// The string as text, for a detail to repeat, when it is no longer than a detail repeats: a longer one is never
  /// decoded.
  fileprivate var text: String? {
    string(atMost: ProviderBodyRefusal.longestEchoedName).map { String(decoding: $0, as: UTF8.self) }
  }

  /// Whether the value is the string `expected`, byte for byte.
  fileprivate func isString(_ expected: String) -> Bool { isString(expected.utf8) }
}
