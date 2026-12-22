// How a history is written down, to be read by a later build. Every key and every value that names a case is
// spelled out here, so that renaming a case cannot change what is already on disk.

private let historyVersion = 1

extension ModelMessage: Codable {
  private enum CodingKeys: String, CodingKey {
    case version = "v"
    case role, parts, providerContent
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    guard try container.decode(Int.self, forKey: .version) == historyVersion else {
      throw DecodingError.dataCorruptedError(
        forKey: .version, in: container, debugDescription: "unknown version")
    }
    let role: Role
    switch try container.decode(String.self, forKey: .role) {
    case "operator": role = .operator_
    case "assistant": role = .assistant
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .role, in: container, debugDescription: "unknown role")
    }
    self.init(
      role: role, parts: try container.decode([ContentPart].self, forKey: .parts),
      providerContent: try container.decode([String: JSONValue].self, forKey: .providerContent))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(historyVersion, forKey: .version)
    switch role {
    case .operator_: try container.encode("operator", forKey: .role)
    case .assistant: try container.encode("assistant", forKey: .role)
    }
    try container.encode(parts, forKey: .parts)
    try container.encode(providerContent, forKey: .providerContent)
  }
}

extension ContentPart: Codable {
  private enum CodingKeys: String, CodingKey {
    case kind, text, id, name, input, content, isError
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    func string(_ key: CodingKeys) throws -> String {
      try container.decode(String.self, forKey: key)
    }
    switch try string(.kind) {
    case "text":
      self = .text(try string(.text))
    case "tool_call":
      self = .toolCall(
        ToolCall(
          id: try string(.id), name: try string(.name),
          input: try container.decode(JSONValue.self, forKey: .input)))
    case "tool_result":
      self = .toolResult(
        id: try string(.id), content: try string(.content),
        isError: try container.decode(Bool.self, forKey: .isError))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .kind, in: container, debugDescription: "unknown kind")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .text(let text):
      try container.encode("text", forKey: .kind)
      try container.encode(text, forKey: .text)
    case .toolCall(let call):
      try container.encode("tool_call", forKey: .kind)
      try container.encode(call.id, forKey: .id)
      try container.encode(call.name, forKey: .name)
      try container.encode(call.input, forKey: .input)
    case .toolResult(let id, let content, let isError):
      try container.encode("tool_result", forKey: .kind)
      try container.encode(id, forKey: .id)
      try container.encode(content, forKey: .content)
      try container.encode(isError, forKey: .isError)
    }
  }
}
