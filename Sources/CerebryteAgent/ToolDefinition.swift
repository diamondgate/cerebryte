/// One named input of a tool.
public struct Parameter: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    /// `maxLength` counts Unicode code points, as JSON Schema does.
    case string(maxLength: Int)
    /// A whole number from `min` to `max`, both included.
    case integer(min: Int, max: Int)
    case boolean
    /// One of the listed strings.
    case enumeration([String])
  }

  public var name: String
  public var kind: Kind
  public var required: Bool
  public var description: String

  public init(name: String, kind: Kind, required: Bool, description: String) {
    self.name = name
    self.kind = kind
    self.required = required
    self.description = description
  }
}

/// A tool as a model is told about it and as the client checks calls to it.
public struct ToolDefinition: Equatable, Sendable {
  /// What running the tool does.
  public enum Effect: Sendable {
    case read
    /// Changes state through a request signed by the operator.
    case signedChange
  }

  public var name: String
  public var description: String
  public var parameters: [Parameter]
  public var effect: Effect
  /// Whether authorizing a call can require the operator to be present.
  public var touchPossible: Bool

  public init(name: String, description: String, parameters: [Parameter], effect: Effect, touchPossible: Bool)
  {
    self.name = name
    self.description = description
    self.parameters = parameters
    self.effect = effect
    self.touchPossible = touchPossible
  }
}

/// Why a tool call's input does not fit the tool's parameters.
public struct InputProblem: Error, Equatable {
  public var message: String
}

extension ToolDefinition {
  /// The JSON Schema of the input object.
  public var inputSchema: JSONValue {
    .object([
      "type": .string("object"),
      "properties": .object(Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.schema) })),
      "required": .array(parameters.filter(\.required).map { .string($0.name) }),
      "additionalProperties": .bool(false),
    ])
  }

  /// Checks a model's input against `inputSchema`, reporting the first thing wrong with it. Names and listed
  /// values are compared by exact scalars, as rules allow by them.
  public func validate(_ input: JSONValue) -> Result<Void, InputProblem> {
    guard case .object(let members) = input else {
      return .failure(InputProblem(message: "input must be a JSON object"))
    }
    let unnamed = members.keys.filter { key in !parameters.contains { $0.name.isExactly(key) } }
    if let unknown = unnamed.min() {
      return .failure(InputProblem(message: "unknown parameter: \(unknown)"))
    }
    for parameter in parameters {
      guard let value = members.first(where: { $0.key.isExactly(parameter.name) })?.value else {
        if parameter.required {
          return .failure(InputProblem(message: "missing required parameter: \(parameter.name)"))
        }
        continue
      }
      if let requirement = parameter.kind.unmetRequirement(of: value) {
        return .failure(InputProblem(message: "\(parameter.name) \(requirement)"))
      }
    }
    return .success(())
  }
}

extension Parameter {
  fileprivate var schema: JSONValue {
    var members: [String: JSONValue] = ["description": .string(description)]
    switch kind {
    case .string(let maxLength):
      members["type"] = .string("string")
      members["maxLength"] = .integer(Int64(maxLength))
    case .integer(let min, let max):
      members["type"] = .string("integer")
      members["minimum"] = .integer(Int64(min))
      members["maximum"] = .integer(Int64(max))
    case .boolean:
      members["type"] = .string("boolean")
    case .enumeration(let values):
      members["type"] = .string("string")
      members["enum"] = .array(values.map { .string($0) })
    }
    return .object(members)
  }
}

extension Parameter.Kind {
  /// What `value` fails to be, worded to follow the parameter's name; nil when it fits.
  fileprivate func unmetRequirement(of value: JSONValue) -> String? {
    switch self {
    case .string(let maxLength):
      guard case .string(let text) = value else { return "must be a string" }
      return text.unicodeScalars.count <= maxLength ? nil : "must be at most \(maxLength) characters"
    case .integer(let min, let max):
      guard case .integer(let number) = value else { return "must be an integer" }
      let fits = number >= Int64(min) && number <= Int64(max)
      return fits ? nil : "must be between \(min) and \(max)"
    case .boolean:
      guard case .bool = value else { return "must be a boolean" }
      return nil
    case .enumeration(let values):
      guard case .string(let text) = value else { return "must be a string" }
      let listed = values.contains { $0.isExactly(text) }
      return listed ? nil : "must be one of: \(values.joined(separator: ", "))"
    }
  }
}
