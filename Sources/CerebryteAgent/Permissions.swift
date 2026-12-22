/// What a rule says about the calls it matches.
public enum RuleEffect: String, Codable, Sendable {
  case allow, ask, deny
}

/// Where a rule came from.
public enum RuleSource: Equatable, Sendable {
  /// Shipped with the client.
  case builtin
  /// The operator's rules file.
  case file
  /// The operator's answer at a prompt, held in memory only.
  case session
}

/// An effect for the calls to one tool, optionally only those with certain arguments.
public struct PermissionRule: Equatable, Sendable {
  public var effect: RuleEffect
  public var tool: String
  /// Arguments a call must have, by name, with these values; empty for every call to the tool.
  public var match: [String: JSONValue]
  public var source: RuleSource
  /// Whether a call may have no arguments besides those in `match`. Only a session rule is ever exact.
  public fileprivate(set) var exactArguments = false

  public init(effect: RuleEffect, tool: String, match: [String: JSONValue], source: RuleSource) {
    self.effect = effect
    self.tool = tool
    self.match = match
    self.source = source
  }
}

/// What to do with one tool call.
public enum Decision: Equatable, Sendable {
  /// Run it without asking, because of a rule from this source; nil when no rule was needed.
  case allow(RuleSource?)
  case ask
  case deny(RuleSource)
}

/// Decides which tool calls run, which need the operator's approval and which are refused.
///
/// Rules see only a call's own arguments, never anything looked up about what they name. Among the operator's
/// rules (file and session) a deny beats an ask, which beats an allow. Built-in rules apply only to calls that
/// none of the operator's rules match: otherwise a built-in ask would outrank every allow the operator gives.
/// A built-in allow is for a read, so it never applies to a tool that changes state, whatever its name.
public struct PermissionEngine: Sendable {
  private static let builtinRules: [PermissionRule] = {
    let reads = ["fleetHealth", "listNodes", "nodeReport", "listJobs", "getJob", "getPolicy"]
    let changes = ["submitDiagnostic", "cancelJob"]
    return reads.map { PermissionRule(effect: .allow, tool: $0, match: [:], source: .builtin) }
      + changes.map { PermissionRule(effect: .ask, tool: $0, match: [:], source: .builtin) }
  }()

  /// Every rule in force, built-in ones first.
  public private(set) var rules: [PermissionRule]

  /// `rules` are the operator's; the built-in rules are added to them.
  public init(rules: [PermissionRule]) {
    self.rules = Self.builtinRules + rules
  }

  /// What to do with `call`, a call to the tool `definition` describes. A tool that can require the operator's
  /// presence is never allowed without asking, and neither is a call that names another tool than `definition`.
  public func decide(_ call: ToolCall, definition: ToolDefinition) -> Decision {
    let matching = rules.filter { rule in
      let allowsBuiltInRead = rule.source == .builtin && rule.effect == .allow
      return rule.matches(call) && (!allowsBuiltInRead || definition.effect == .read)
    }
    let operators = matching.filter { $0.source != .builtin }
    let applicable = operators.isEmpty ? matching : operators

    if let denial = applicable.first(where: { $0.effect == .deny }) { return .deny(denial.source) }
    if applicable.contains(where: { $0.effect == .ask }) { return .ask }
    guard !definition.touchPossible, call.name.isExactly(definition.name) else { return .ask }
    if let allowance = applicable.first { return .allow(allowance.source) }
    return definition.effect == .read ? .allow(nil) : .ask
  }

  /// Allows calls like `call` for the rest of the session: to the same tool, and with `exactArguments` only with
  /// the same arguments. A call whose input is not an object adds nothing.
  public mutating func addSessionRule(for call: ToolCall, exactArguments: Bool) {
    guard case .object(let arguments) = call.input else { return }
    var rule = PermissionRule(
      effect: .allow, tool: call.name, match: exactArguments ? arguments : [:], source: .session)
    rule.exactArguments = exactArguments
    rules.append(rule)
  }

  /// Puts the file rules among `fileRules` in place of the earlier ones, keeping built-in and session rules.
  mutating func replaceFileRules(_ fileRules: [PermissionRule]) {
    rules =
      rules.filter { $0.source == .builtin } + fileRules.filter { $0.source == .file }
      + rules.filter { $0.source == .session }
  }

  mutating func addSessionRule(_ rule: PermissionRule) {
    var rule = rule
    rule.source = .session
    rules.append(rule)
  }

  /// Removes every session rule equal to `rule`, and says whether there was one.
  mutating func removeSessionRule(_ rule: PermissionRule) -> Bool {
    let count = rules.count
    rules.removeAll { $0.source == .session && $0 == rule }
    return rules.count < count
  }
}

extension PermissionRule {
  /// An argument that cannot be compared with the rule's value counts as a match for a deny or an ask and not
  /// for an allow, so that doubt never lets a call run. For the same reason names and strings that are only
  /// canonically equivalent match a deny or an ask, while an allow needs their exact scalars.
  fileprivate func matches(_ call: ToolCall) -> Bool {
    guard call.name.isExactly(tool) else { return false }
    let restricts = effect != .allow
    guard case .object(let arguments) = call.input else { return match.isEmpty || restricts }
    if exactArguments && arguments.count != match.count { return false }
    return match.allSatisfy { name, expected in
      guard let argument = arguments.value(named: name, canonically: restricts) else { return false }
      return argument.equals(expected, canonically: restricts) ?? restricts
    }
  }
}

extension [String: JSONValue] {
  /// The value under `name` exactly, or with `canonically` under a key canonically equivalent to it.
  fileprivate func value(named name: String, canonically: Bool) -> JSONValue? {
    canonically ? self[name] : first { $0.key.isExactly(name) }?.value
  }
}

extension JSONValue {
  /// Whether two values are the same, with numbers compared by value and strings by their exact scalars, or
  /// with `canonically` by canonical equivalence; nil when they are of different kinds and so cannot be
  /// compared.
  fileprivate func equals(_ other: JSONValue, canonically: Bool) -> Bool? {
    switch (self, other) {
    case (.null, .null): true
    case (.bool(let left), .bool(let right)): left == right
    case (.integer(let left), .integer(let right)): left == right
    case (.number(let left), .number(let right)): left == right
    case (.integer(let whole), .number(let real)), (.number(let real), .integer(let whole)):
      Int64(exactly: real) == whole
    case (.string(let left), .string(let right)): canonically ? left == right : left.isExactly(right)
    case (.array(let left), .array(let right)):
      left.count == right.count
        ? Self.allEqual(zip(left, right).map { $0.equals($1, canonically: canonically) }) : false
    case (.object(let left), .object(let right)):
      left.count == right.count
        ? Self.allEqual(
          left.map { name, value in
            guard let match = right.value(named: name, canonically: canonically) else { return false }
            return value.equals(match, canonically: canonically)
          }) : false
    default: nil
    }
  }

  /// False when any pair differs, else nil when any pair cannot be compared.
  private static func allEqual(_ results: [Bool?]) -> Bool? {
    if results.contains(false) { return false }
    return results.contains(nil) ? nil : true
  }
}

extension String {
  /// Equality of Unicode scalars. `==` also equates canonically equivalent strings, such as the Kelvin sign
  /// and "K", which are different names and values to whoever receives them.
  func isExactly(_ other: String) -> Bool {
    unicodeScalars.elementsEqual(other.unicodeScalars)
  }
}
