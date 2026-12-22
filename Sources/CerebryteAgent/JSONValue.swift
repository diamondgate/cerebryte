import Foundation

/// Any JSON value, such as a tool call's input or a provider's own message content.
public enum JSONValue: Codable, Equatable, Sendable {
  case null
  case bool(Bool)
  /// A whole number that `Int64` holds, kept exactly. A schema's "integer" accepts only this case.
  case integer(Int64)
  /// Any other number. A schema's "number" accepts both this case and `integer`.
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  /// Above this magnitude not every integer has a `Double`, so one too large for `Int64` could not be kept.
  private static let firstInexactInteger = 0x1p53

  /// Decoding recurses once per level, so unbounded nesting from outside would exhaust a thread's stack.
  private static let maxDepth = 64

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard decoder.codingPath.count < Self.maxDepth else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "nested too deeply")
    }
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      // `Int64` has no negative zero, so that one stays a double.
      let isNegativeZero = try value == 0 && container.decode(Double.self).sign == .minus
      self = isNegativeZero ? .number(-0.0) : .integer(value)
    } else if let value = try? container.decode(Double.self) {
      guard abs(value) < Self.firstInexactInteger || value != value.rounded() else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "integer out of range")
      }
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else {
      // Only a type mismatch means "not an array"; an element's own error has to reach the caller.
      do {
        self = .array(try container.decode([JSONValue].self))
      } catch DecodingError.typeMismatch {
        self = .object(try container.decode([String: JSONValue].self))
      }
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .integer(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }

  /// The value as JSON with sorted object keys, so that equal values always give the same bytes.
  public func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self)
  }

  /// The member named `key` of an object; nil when there is none or the value is not an object.
  public subscript(key: String) -> JSONValue? {
    guard case .object(let members) = self else { return nil }
    return members[key]
  }
}
