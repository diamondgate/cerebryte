/// A call waiting for the operator's answer.
public struct ApprovalRequest: Sendable {
  /// The call as it would run: the model's arguments, with the tool's defaults filled in. Its strings are untrusted
  /// and must be sanitized before they are shown.
  public var call: ToolCall
  public var definition: ToolDefinition
  /// One line for each argument, safe to show: nothing in it can move, hide or reorder text.
  public var summary: [String]

  public init(call: ToolCall, definition: ToolDefinition, summary: [String]) {
    self.call = call
    self.definition = definition
    self.summary = summary
  }
}

/// The operator's answer.
public enum ApprovalDecision: Equatable, Sendable {
  case once
  /// Also stop asking this session: for the same tool, and with `exactArguments` only for the same arguments.
  case session(exactArguments: Bool)
  case decline
}

/// Asks the operator about a call.
public protocol Approver: Sendable {
  /// Must return when its task is canceled; the answer is then ignored.
  func approve(_ request: ApprovalRequest) async -> ApprovalDecision
}

extension ApprovalRequest {
  /// A request whose summary lists the call's arguments by name, each one the model did not give in `given`
  /// marked as a default.
  init(call: ToolCall, definition: ToolDefinition, given: JSONValue) {
    var lines: [String] = []
    if case .object(let arguments) = call.input {
      var named: Set<[Unicode.Scalar]> = []
      if case .object(let members) = given { named = Set(members.keys.map { Array($0.unicodeScalars) }) }
      lines = arguments.sorted { $0.key < $1.key }.map { name, value in
        let json = (try? value.encoded()).map { String(decoding: $0, as: UTF8.self) }
        let mark = named.contains(Array(name.unicodeScalars)) ? "" : " (default)"
        return "\(Self.visible(name)): \(Self.visible(json ?? "(cannot be shown)"))\(mark)"
      }
    }
    self.init(call: call, definition: definition, summary: lines)
  }

  /// `text` with every character that does not show as itself written as its code point.
  private static func visible(_ text: String) -> String {
    text.unicodeScalars.reduce(into: "") { shown, scalar in
      if scalar.isHidden {
        shown += "\\u{\(String(scalar.value, radix: 16))}"
      } else {
        shown.unicodeScalars.append(scalar)
      }
    }
  }
}

extension Unicode.Scalar {
  /// Whether it does not show as itself: a control or format character, a line or paragraph separator, one for
  /// private use or not yet assigned, or one that a display may ignore.
  var isHidden: Bool {
    switch properties.generalCategory {
    case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: true
    default: properties.isDefaultIgnorableCodePoint
    }
  }
}
