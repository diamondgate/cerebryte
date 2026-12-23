import CerebryteAgent
import Foundation
import Logging
import Synchronization

/// Makes the conversations of one run of the tui: the first, and each one `/clear` starts.
struct ConversationMaker: Sendable {
  let system: String
  let tools: [Tool]
  let router: Router
  let approver: any Approver
  let journal: AuditJournal
  let metrics: AgentMetrics
  let logger: Logger

  /// A conversation with an id of its own, on the configured routes, with no rules but the built-in ones.
  func make() throws(ConversationError) -> Conversation {
    try Conversation(
      system: system, tools: tools, router: router, permissions: PermissionEngine(rules: []),
      approver: approver,
      journal: journal, metrics: metrics, logger: logger)
  }
}

/// What the operator can type after a slash. Only lines the operator submits in the editor reach it, never the
/// model's text.
final class SlashCommands: SlashCommandTable {
  static let rulesFileName = "tui-permissions.json"

  static let help = [
    "/help: this list",
    "/permissions: the rules in force, numbered, with where each comes from",
    "/permissions allow|ask|deny <tool>[(name=value,…)] [--session]: add a rule to \(rulesFileName), or with "
      + "--session to this conversation only; a value is JSON, or else text",
    "/permissions remove <n>: remove rule n of the list",
    "/model: the routes, the conversation's marked *",
    "/model <route>: answer with that route from the next request",
    "/stats: this run's requests, tokens, tool calls and approvals, and which credential source answered",
    "/clear: start a new conversation; session rules and a /model choice do not carry over",
    "/quit: leave; Ctrl-D on an empty line does too",
  ]

  private static let permissionsUsage =
    "usage: /permissions allow|ask|deny <tool>[(name=value,…)] [--session], or /permissions remove <n>"

  private let current: Mutex<Conversation>
  private let maker: ConversationMaker
  private let rulesPath: String
  private let credentials: CredentialChain

  /// - Parameters:
  ///   - rulesPath: the operator's rules file, which file rules are saved to.
  ///   - credentials: the chain the providers take credentials from, to name the source that answered.
  init(conversation: Conversation, maker: ConversationMaker, rulesPath: String, credentials: CredentialChain)
  {
    current = Mutex(conversation)
    self.maker = maker
    self.rulesPath = rulesPath
    self.credentials = credentials
  }

  /// The conversation the app is showing.
  var conversation: Conversation { current.withLock { $0 } }

  private var definitions: [ToolDefinition] { maker.tools.map(\.definition) }

  func run(_ line: String, turnRunning: Bool) async -> SlashCommandOutcome? {
    let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let name = words.first else { return nil }
    let arguments = Array(words.dropFirst())
    switch name {
    case "help": return arguments.isEmpty ? .notices(Self.help) : .notices(["usage: /help"])
    case "permissions": return .notices(await permissions(arguments))
    case "model": return .notices(await model(arguments))
    case "stats": return .notices(arguments.isEmpty ? await stats() : ["usage: /stats"])
    case "clear":
      return arguments.isEmpty ? await clear(turnRunning: turnRunning) : .notices(["usage: /clear"])
    case "quit": return arguments.isEmpty ? .quit : .notices(["usage: /quit"])
    default: return nil
    }
  }

  // MARK: /permissions

  private func permissions(_ arguments: [String]) async -> [String] {
    guard let verb = arguments.first else { return await listing() }
    if verb == "remove" {
      guard arguments.count == 2, let number = Int(arguments[1]) else { return [Self.permissionsUsage] }
      return await remove(number)
    }
    guard let effect = RuleEffect(rawValue: verb), arguments.count > 1 else { return [Self.permissionsUsage] }
    var words = arguments.dropFirst()
    let session = words.last == "--session"
    if session { words = words.dropLast() }
    switch RuleText.rule(words.joined(separator: " "), effect: effect, source: session ? .session : .file) {
    case .failure(let refusal): return [refusal.message]
    case .success(let rule):
      if let refusal = refusal(of: rule) { return [refusal] }
      return session ? await addSessionRule(rule) : await addFileRule(rule)
    }
  }

  private func listing() async -> [String] {
    let rules = await conversation.rules
    return rules.enumerated().map { index, rule in
      "\(index + 1)  \(RuleText.shown(rule))  (\(Self.origin(rule)))"
    }
  }

  private static func origin(_ rule: PermissionRule) -> String {
    switch rule.source {
    case .builtin: "built-in"
    case .file: rulesFileName
    case .session: rule.exactArguments ? "session, these arguments only" : "session"
    }
  }

  /// Why the conversation would refuse `rule`, so that the file is not written with a rule it would refuse.
  private func refusal(of rule: PermissionRule) -> String? {
    guard
      let definition = definitions.first(where: {
        $0.name.unicodeScalars.elementsEqual(rule.tool.unicodeScalars)
      })
    else { return describe(.unknownTool(rule.tool)) }
    guard rule.effect != .allow || !definition.touchPossible else {
      return describe(.touchToolCannotBeAllowed(rule.tool))
    }
    return nil
  }

  private func addSessionRule(_ rule: PermissionRule) async -> [String] {
    do throws(ConversationControlError) {
      try await conversation.addSessionRule(rule)
    } catch {
      return [describe(error)]
    }
    return ["added for this conversation: \(RuleText.shown(rule))"]
  }

  private func addFileRule(_ rule: PermissionRule) async -> [String] {
    let fileRules = await conversation.rules.filter { $0.source == .file }
    if let refusal = await replaceFileRules(with: fileRules + [rule]) { return [refusal] }
    return ["added to \(Self.rulesFileName): \(RuleText.shown(rule))"]
  }

  private func remove(_ number: Int) async -> [String] {
    let conversation = conversation
    let rules = await conversation.rules
    guard rules.indices.contains(number - 1) else {
      return ["no rule is numbered \(number); /permissions lists them"]
    }
    let rule = rules[number - 1]
    switch rule.source {
    case .builtin:
      return ["rule \(number) is built in and cannot be removed; add a deny or ask rule to override it"]
    case .session:
      _ = await conversation.removeSessionRule(rule)
      return ["removed from this conversation: \(RuleText.shown(rule))"]
    case .file:
      let builtIn = rules.prefix { $0.source == .builtin }.count
      var fileRules = rules.filter { $0.source == .file }
      fileRules.remove(at: number - 1 - builtIn)
      if let refusal = await replaceFileRules(with: fileRules) { return [refusal] }
      return ["removed from \(Self.rulesFileName): \(RuleText.shown(rule))"]
    }
  }

  /// Saves `rules` as the file, then puts them in force; the refusal, if either step refused. The file is written
  /// first, so that no rule is in force that the file does not hold.
  private func replaceFileRules(with rules: [PermissionRule]) async -> String? {
    let (path, definitions) = (rulesPath, definitions)
    do throws(RulesFileError) {
      try await Blocking.run { () throws(RulesFileError) in
        try RulesFile.save(rules, to: path, definitions: definitions)
      }
    } catch {
      return "\(Self.rulesFileName) was not changed: \(RuleText.describe(error))"
    }
    do throws(ConversationControlError) {
      try await conversation.replaceFileRules(rules)
    } catch {
      return describe(error)
    }
    return nil
  }

  // MARK: /model, /stats, /clear

  private func model(_ arguments: [String]) async -> [String] {
    let conversation = conversation
    guard let name = arguments.first else {
      let chosen = await conversation.conversationRoute.name
      return await conversation.routes.map { route in
        (route.name == chosen ? "* " : "  ") + "\(route.name): \(Self.described(route))"
          + (route.fallback.map { ", falls back to \($0)" } ?? "")
      }
    }
    guard arguments.count == 1 else { return ["usage: /model, or /model <route>"] }
    do throws(ConversationControlError) {
      try await conversation.switchRoute(to: name)
    } catch {
      return [describe(error)]
    }
    return ["route \(name) from the next request: \(Self.described(await conversation.conversationRoute))"]
  }

  private func stats() async -> [String] {
    let route = await conversation.conversationRoute
    let counted = maker.metrics.summary()
    return [
      "route: \(route.name) (\(Self.described(route)))",
      "credential: " + (credentials.lastSource ?? "none given yet"),
    ] + (counted.isEmpty ? ["nothing counted yet"] : counted)
  }

  private func clear(turnRunning: Bool) async -> SlashCommandOutcome {
    guard !turnRunning else {
      return .notices(["a turn is running; wait for its answer, or press Esc to interrupt it, then /clear"])
    }
    let fileRules = await conversation.rules.filter { $0.source == .file }
    let fresh: Conversation
    do throws(ConversationError) {
      fresh = try maker.make()
    } catch {
      return .notices(["no new conversation: \(error)"])
    }
    do throws(ConversationControlError) {
      try await fresh.replaceFileRules(fileRules)
    } catch {
      return .notices([describe(error)])
    }
    current.withLock { $0 = fresh }
    return .newConversation(
      fresh, notices: ["a new conversation; session rules and a /model choice were not carried over"])
  }

  private static func described(_ route: Route) -> String {
    "\(route.provider) \(route.model), effort \(route.effort)"
  }

  private func describe(_ error: ConversationControlError) -> String {
    switch error {
    case .turnRunning: "a turn is running; switch the route once it ends, or press Esc to interrupt it"
    case .routing(.unknownRoute(let name)):
      "no route is named \(name); the routes are: \(maker.router.routes.map(\.name).joined(separator: ", "))"
    case .routing(let error): "the route was not switched: \(error)"
    case .touchToolCannotBeAllowed(let tool):
      "\(RuleText.bounded(tool)) can require your presence, so no rule may allow it; it always asks"
    case .unknownTool(let tool):
      "no tool is named \(RuleText.bounded(tool)); the tools are: "
        + definitions.map(\.name).joined(separator: ", ")
    }
  }
}

/// Rules as the operator types and reads them: `tool(name=value,…)`.
enum RuleText {
  struct Refusal: Error {
    let message: String
  }

  /// The rule `text` names, `tool` or `tool(name=value,…)`. A value is JSON where it reads as JSON, so that
  /// `exit_code=1` is a number, and text otherwise, so that `band=interactive` is a string.
  static func rule(_ text: String, effect: RuleEffect, source: RuleSource) -> Result<PermissionRule, Refusal>
  {
    let text = text.trimmingCharacters(in: .whitespaces)
    let usage = Refusal(message: "a rule is <tool> or <tool>(name=value,…)")
    guard let open = text.firstIndex(of: "(") else {
      guard !text.isEmpty, !text.contains(where: \.isWhitespace), !text.contains(")") else {
        return .failure(usage)
      }
      return .success(PermissionRule(effect: effect, tool: text, match: [:], source: source))
    }
    let tool = String(text[..<open])
    guard !tool.isEmpty, !tool.contains(where: \.isWhitespace), text.last == ")" else {
      return .failure(usage)
    }
    let inner = text[text.index(after: open)..<text.index(before: text.endIndex)]
    var match: [String: JSONValue] = [:]
    for pair in inner.split(separator: ",", omittingEmptySubsequences: false) {
      guard let equals = pair.firstIndex(of: "=") else { return .failure(usage) }
      let name = pair[..<equals].trimmingCharacters(in: .whitespaces)
      let value = pair[pair.index(after: equals)...].trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty, !value.isEmpty else { return .failure(usage) }
      guard match[name] == nil else {
        return .failure(Refusal(message: "\(bounded(name)) is named twice in the rule"))
      }
      match[name] = (try? JSONDecoder().decode(JSONValue.self, from: Data(value.utf8))) ?? .string(value)
    }
    return .success(PermissionRule(effect: effect, tool: tool, match: match, source: source))
  }

  /// `effect tool(name=value,…)`, each value as JSON.
  static func shown(_ rule: PermissionRule) -> String {
    let arguments = rule.match.sorted { $0.key < $1.key }.map { name, value in
      "\(name)=" + ((try? value.encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "?")
    }
    return "\(rule.effect.rawValue) \(rule.tool)"
      + (arguments.isEmpty ? "" : "(\(arguments.joined(separator: ",")))")
  }

  static func describe(_ error: RulesFileError) -> String {
    switch error {
    case .insecureMode: "its mode is not 0600"
    case .notOwned: "it belongs to another user"
    case .malformed(let reason): reason
    case .allowOnTouchTool(let tool): "\(bounded(tool)) can require your presence, so no rule may allow it"
    }
  }

  /// At most 64 characters of what the operator typed, to be repeated in a refusal.
  static func bounded(_ text: String) -> String {
    text.count > 64 ? text.prefix(64) + "…" : text
  }
}
