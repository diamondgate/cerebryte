import CerebryteAgent
import Foundation
import Logging
import Synchronization

/// Makes the conversations of one run of the tui: the first, each one `/clear` starts, and each one resumed.
struct ConversationMaker: Sendable {
  let system: String
  let tools: [Tool]
  let router: Router
  let approver: any Approver
  let journal: AuditJournal
  let metrics: AgentMetrics
  let logger: Logger

  /// The conversation `id`, going on from `history`, on `router`'s routes or else the configured ones, with no
  /// rules but the built-in ones. Each message added and each answer the operator gives is kept in `transcript`.
  func make(
    id: String = UUID().uuidString, history: [ModelMessage] = [], router: Router? = nil,
    transcript: ConversationTranscript? = nil
  ) throws(ConversationError) -> Conversation {
    var approver = approver
    var onAppend: (@Sendable (ModelMessage) -> Void)?
    if let transcript {
      approver = TranscribingApprover(approver: approver, transcript: transcript)
      onAppend = { transcript.append($0) }
    }
    return try Conversation(
      system: system, tools: tools, router: router ?? self.router, permissions: PermissionEngine(rules: []),
      approver: approver, journal: journal, metrics: metrics, logger: logger, history: history,
      onAppend: onAppend, id: id)
  }
}

/// What the operator can type after a slash. Only lines the operator submits in the editor reach it, never the
/// model's text.
final class SlashCommands: SlashCommandTable {
  static let rulesFileName = "tui-permissions.json"

  /// Writes rules to the file at a path and returns the bytes written, as `RulesFile.save` does.
  typealias SaveRules =
    @Sendable ([PermissionRule], String, [ToolDefinition]) throws(RulesFileError) -> Data
  static let writeRules: SaveRules = { rules, path, definitions throws(RulesFileError) in
    try RulesFile.save(rules, to: path, definitions: definitions)
  }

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
    "/resume: the conversations kept last, numbered, newest first",
    "/resume <n>: go on with conversation n of that list, on its route; its session rules are not restored",
    "/quit: leave; Ctrl-D on an empty line does too",
  ]

  private static let permissionsUsage =
    "usage: /permissions allow|ask|deny <tool>[(name=value,…)] [--session], or /permissions remove <n>"
  static let transcriptsOff =
    "transcripts are off in \(TuiSettings.fileName), so no conversation is kept to resume"

  /// The operator's rules file as this run knows it.
  private struct RulesFileState {
    /// The rules it held when it was loaded or last saved, in force or not.
    var rules: [PermissionRule]
    /// Why the conversation refused them, so that none of them is in force; nil while they are.
    var problem: String?
    /// Its bytes then; nil when there was no file.
    var contents: Data?
  }

  private enum Saved: Sendable {
    case saved(Data)
    /// The file is not as this run last read or wrote it.
    case changedElsewhere
  }

  private let current: Mutex<Conversation>
  private let file: Mutex<RulesFileState>
  private let maker: ConversationMaker
  private let rulesPath: String
  private let credentials: CredentialChain
  /// Nil when transcripts are off.
  private let keeper: ConversationKeeper?
  private let saveRules: SaveRules
  /// The conversations `/resume` listed last, which `/resume <n>` numbers.
  private let resumable = Mutex<[TranscriptSummary]>([])

  /// Call ``applyLoadedFile()`` before any command, to put the loaded rules in force.
  ///
  /// - Parameters:
  ///   - rulesPath: the operator's rules file, which file rules are saved to.
  ///   - loadedRules: the rules the file held when it was loaded, and `loadedContents` its bytes then.
  ///   - credentials: the chain the providers take credentials from, to name the source that answered.
  ///   - keeper: what keeps the conversations; nil when transcripts are off.
  ///   - saveRules: what writes the rules file. Tests stand in for it to change the file as it is saved.
  init(
    conversation: Conversation, maker: ConversationMaker, rulesPath: String, loadedRules: [PermissionRule],
    loadedContents: Data?, credentials: CredentialChain, keeper: ConversationKeeper? = nil,
    saveRules: @escaping SaveRules = SlashCommands.writeRules
  ) {
    current = Mutex(conversation)
    file = Mutex(RulesFileState(rules: loadedRules, contents: loadedContents))
    self.maker = maker
    self.rulesPath = rulesPath
    self.credentials = credentials
    self.keeper = keeper
    self.saveRules = saveRules
  }

  /// The conversation the app is showing.
  var conversation: Conversation { current.withLock { $0 } }

  private var definitions: [ToolDefinition] { maker.tools.map(\.definition) }

  /// The bytes of the file at `path`, to tell whether something else changed it; nil when there is none.
  static func contents(at path: String) -> Data? {
    FileManager.default.contents(atPath: path)
  }

  /// Puts the loaded rules in force, unless the conversation refuses them as a whole: then none of them is, and
  /// the notice returned says why.
  func applyLoadedFile() async -> String? {
    let rules = file.withLock { $0.rules }
    do throws(ConversationControlError) {
      try await conversation.replaceFileRules(rules)
      return nil
    } catch {
      let problem = Self.problem(error)
      file.withLock { $0.problem = problem }
      return "\(Self.rulesFileName) is not in force, so no rule of it is: \(problem); /permissions changes it"
    }
  }

  func run(_ line: String, turnRunning: Bool) async -> SlashCommandOutcome? {
    let line = line.drop(while: \.isWhitespace)
    let name = String(line.prefix { !$0.isWhitespace })
    guard !name.isEmpty else { return nil }
    let rest = line.dropFirst(name.count)
    let arguments = rest.split(whereSeparator: \.isWhitespace).map(String.init)
    switch name {
    case "help": return arguments.isEmpty ? .notices(Self.help) : .notices(["usage: /help"])
    case "permissions": return .notices(await permissions(rest))
    case "model": return .notices(await model(arguments))
    case "stats": return .notices(arguments.isEmpty ? await stats() : ["usage: /stats"])
    case "clear":
      return arguments.isEmpty ? await clear(turnRunning: turnRunning) : .notices(["usage: /clear"])
    case "resume": return await resume(arguments, turnRunning: turnRunning)
    case "quit": return arguments.isEmpty ? .quit : .notices(["usage: /quit"])
    default: return nil
    }
  }

  // MARK: /permissions

  /// - Parameter rest: what follows `/permissions`, as typed: a rule's values keep their spaces.
  private func permissions(_ rest: Substring) async -> [String] {
    let arguments = rest.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let verb = arguments.first else { return await listing() }
    if verb == "remove" {
      guard arguments.count == 2, let number = Int(arguments[1]) else { return [Self.permissionsUsage] }
      return await remove(number)
    }
    guard let effect = RuleEffect(rawValue: verb), arguments.count > 1 else { return [Self.permissionsUsage] }
    var spec = rest.drop(while: \.isWhitespace).dropFirst(verb.count)
    while spec.last?.isWhitespace == true { spec = spec.dropLast() }
    let session = arguments.last == "--session"
    if session { spec = spec.dropLast("--session".count) }
    switch RuleText.rule(String(spec), effect: effect, source: session ? .session : .file) {
    case .failure(let refusal): return [refusal.message]
    case .success(let rule):
      if let refused = check([rule]) { return [describe(refused)] }
      return session ? await addSessionRule(rule) : await addFileRule(rule)
    }
  }

  /// Every rule, numbered as `/permissions` lists them: built-in ones, the file's, in force or not, then the
  /// session's.
  private func listed() async -> [PermissionRule] {
    let rules = await conversation.rules
    let fileRules = file.withLock { $0.rules }
    return rules.filter { $0.source == .builtin } + fileRules + rules.filter { $0.source == .session }
  }

  private func listing() async -> [String] {
    let problem = file.withLock { $0.problem }
    return await listed().enumerated().map { index, rule in
      "\(index + 1)  \(RuleText.shown(rule))  (\(Self.origin(rule, problem: problem)))"
    }
  }

  private static func origin(_ rule: PermissionRule, problem: String?) -> String {
    switch rule.source {
    case .builtin: "built-in"
    case .file: problem.map { "\(rulesFileName), not in force: \($0)" } ?? rulesFileName
    case .session: rule.exactArguments ? "session, these arguments only" : "session"
    }
  }

  /// What the conversation would refuse `rules` for, checked here so that the file is never written with a list
  /// it would refuse.
  private func check(_ rules: [PermissionRule]) -> ConversationControlError? {
    offenders(rules).first
  }

  private func allowsTouchTool(_ rule: PermissionRule) -> Bool {
    if case .touchToolCannotBeAllowed = offenders([rule]).first { return true }
    return false
  }

  /// Why the conversation would refuse each rule of `rules` that it would refuse, in order.
  private func offenders(_ rules: [PermissionRule]) -> [ConversationControlError] {
    let definitions = definitions
    return rules.compactMap { $0.refusal(among: definitions) }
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
    let fileRules = file.withLock { $0.rules }
    if let refusal = await save(fileRules + [rule]) { return [refusal] }
    return ["added to \(Self.rulesFileName): \(RuleText.shown(rule))"]
  }

  private func remove(_ number: Int) async -> [String] {
    let rules = await listed()
    // Compared before any arithmetic: the number is whatever the operator typed.
    guard number >= 1, number <= rules.count else {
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
      return await removeFileRule(
        at: number - 1 - rules.prefix { $0.source == .builtin }.count, numbered: number)
    }
  }

  /// Removes the file's rule at `index`, rule `number` of the list. A file that allows a tool needing the operator's
  /// presence cannot be written while any such rule is in it, so removing one removes them all, which only narrows
  /// what runs without asking; removing any other rule first is refused.
  private func removeFileRule(at index: Int, numbered number: Int) async -> [String] {
    var fileRules = file.withLock { $0.rules }
    let offending = offenders(fileRules).count
    let touchAllows = fileRules.indices.filter { allowsTouchTool(fileRules[$0]) }
    let firstNumber = number - index
    if let first = touchAllows.first, !touchAllows.contains(index) {
      return [
        "remove rule \(first + firstNumber) first: it allows \(RuleText.bounded(fileRules[first].tool)), which "
          + "needs your presence"
      ]
    }
    let removing = touchAllows.contains(index) ? touchAllows : [index]
    let rule = fileRules[index]
    let others = removing.filter { $0 != index }.map {
      "\($0 + firstNumber) (\(RuleText.shown(fileRules[$0])))"
    }
    for dropped in removing.reversed() { fileRules.remove(at: dropped) }
    if let refusal = await save(fileRules, repairing: offending) { return [refusal] }
    var lines = [
      others.isEmpty
        ? "removed from \(Self.rulesFileName): \(RuleText.shown(rule))"
        : "removed rule \(number) (\(RuleText.shown(rule))), and also rule\(others.count > 1 ? "s" : "") "
          + "\(others.joined(separator: ", ")): no rule may allow a tool that needs your presence"
    ]
    if let problem = file.withLock({ $0.problem }) {
      lines.append("\(Self.rulesFileName) is still not in force: \(problem)")
    }
    return lines
  }

  /// Saves `rules` as the file, then puts them in force; the refusal, if any step refused. Nothing is written for
  /// a list the conversation would refuse, or over a file that something else changed since this run last read or
  /// wrote it: its rules would be lost. The file is written first, so that no rule is in force that it does not
  /// hold.
  ///
  /// - Parameter repairing: for a removal, how many rules the file held that the conversation refuses. A list
  ///   with fewer is saved all the same, and stays out of force until it has none, so that a file can be repaired
  ///   one rule at a time.
  private func save(_ rules: [PermissionRule], repairing: Int? = nil) async -> String? {
    let offending = offenders(rules)
    if let refused = offending.first, offending.count >= repairing ?? 0 {
      return "\(Self.rulesFileName) was not changed: \(Self.problem(refused)); remove that rule first"
    }
    let (path, definitions, saveRules) = (rulesPath, definitions, saveRules)
    let expected = file.withLock { $0.contents }
    let saved: Saved
    do throws(RulesFileError) {
      saved = try await Blocking.run { () throws(RulesFileError) -> Saved in
        guard SlashCommands.contents(at: path) == expected else { return .changedElsewhere }
        return .saved(try saveRules(rules, path, definitions))
      }
    } catch {
      return "\(Self.rulesFileName) was not changed: \(RuleText.describe(error))"
    }
    guard case .saved(let contents) = saved else {
      return "\(Self.rulesFileName) changed since it was loaded; restart cerebryte tui to pick up the change"
    }
    let problem = offending.first.map(Self.problem)
    file.withLock { $0 = RulesFileState(rules: rules, problem: problem, contents: contents) }
    guard problem == nil else { return nil }
    do throws(ConversationControlError) {
      try await conversation.replaceFileRules(rules)
    } catch {
      return describe(error)
    }
    return nil
  }

  /// Why a list of file rules cannot be in force.
  private static func problem(_ error: ConversationControlError) -> String {
    switch error {
    case .unknownTool(let tool): "it names \(RuleText.bounded(tool)), which is no tool"
    case .touchToolCannotBeAllowed(let tool):
      "it allows \(RuleText.bounded(tool)), which can require your presence and so always asks"
    case .unknownArgument(let tool, let argument):
      "it matches \(RuleText.bounded(argument)), which \(RuleText.bounded(tool)) does not take"
    case .unfitArgumentValue(_, let argument, let value, let requirement):
      "it matches \(RuleText.bounded(argument)) on \(RuleText.bounded(RuleText.shown(value))), which no call can give it: "
        + "\(RuleText.bounded(argument)) \(requirement)"
    case .turnRunning, .routing: "\(error)"
    }
  }

  // MARK: /model, /stats, /clear, /resume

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
    keeper?.switched(conversation, to: name)
    return ["route \(name) from the next request: \(Self.described(await conversation.conversationRoute))"]
  }

  private func stats() async -> [String] {
    let route = await conversation.conversationRoute
    let counted = maker.metrics.summary()
    return [
      "route: \(route.name) (\(Self.described(route)))",
      "credential: " + (credentials.lastSource ?? "none"),
    ] + (counted.isEmpty ? ["nothing counted yet"] : counted)
  }

  private func clear(turnRunning: Bool) async -> SlashCommandOutcome {
    guard !turnRunning else {
      return .notices(["a turn is running; wait for its answer, or press Esc to interrupt it, then /clear"])
    }
    let opened: OpenedConversation
    do throws(ConversationError) {
      if let keeper {
        opened = try await keeper.start()
      } else {
        opened = OpenedConversation(conversation: try maker.make())
      }
    } catch {
      return .notices(["no new conversation: \(error)"])
    }
    return await goOn(
      with: opened, saying: ["a new conversation; session rules and a /model choice were not carried over"])
  }

  /// `/resume` lists the conversations kept last, and `/resume <n>` goes on with the one numbered `n` there.
  private func resume(_ arguments: [String], turnRunning: Bool) async -> SlashCommandOutcome {
    guard arguments.count <= 1 else { return .notices(["usage: /resume, or /resume <n>"]) }
    guard let keeper else { return .notices([Self.transcriptsOff]) }
    guard !turnRunning else {
      return .notices(["a turn is running; wait for its answer, or press Esc to interrupt it, then /resume"])
    }
    guard let choice = arguments.first else { return .notices(await resumableListing()) }
    guard let number = Int(choice) else { return .notices(["usage: /resume, or /resume <n>"]) }
    let listed = resumable.withLock { $0 }
    guard !listed.isEmpty else { return .notices(["/resume lists the conversations kept; then /resume <n>"]) }
    // Compared before any arithmetic: the number is whatever the operator typed.
    guard number >= 1, number <= listed.count else {
      return .notices(["no conversation is numbered \(number); /resume lists them"])
    }
    let opened: OpenedConversation
    do throws(ConversationError) {
      opened = try await keeper.resume(listed[number - 1].id)
    } catch {
      return .notices(["no conversation: \(error)"])
    }
    resumable.withLock { $0 = [] }
    return await goOn(with: opened)
  }

  /// The conversations kept last, numbered for `/resume <n>`, each by its title and when it was last written to.
  func resumableListing() async -> [String] {
    guard let keeper else { return [Self.transcriptsOff] }
    let listed: [TranscriptSummary]
    do throws(TranscriptError) {
      listed = try await keeper.recent()
    } catch {
      return ["no conversation can be listed: \(error.reason)"]
    }
    resumable.withLock { $0 = listed }
    guard !listed.isEmpty else { return ["no conversation is kept to resume"] }
    return listed.enumerated().map { index, summary in
      "\(index + 1)  \(ConversationKeeper.shown(title: summary.title))  "
        + "(\(summary.lastWritten.formatted(.iso8601)))"
    } + ["/resume <n> goes on with conversation n"]
  }

  /// Goes on with `opened`, under the rules file's rules when they are in force, as the conversation the app shows.
  private func goOn(with opened: OpenedConversation, saying lines: [String] = []) async -> SlashCommandOutcome
  {
    let fileRules = file.withLock { $0.problem == nil ? $0.rules : [] }
    do throws(ConversationControlError) {
      try await opened.conversation.replaceFileRules(fileRules)
    } catch {
      return .notices([describe(error)])
    }
    current.withLock { $0 = opened.conversation }
    return .newConversation(opened.conversation, notices: lines + opened.notices, input: opened.input)
  }

  private static func described(_ route: Route) -> String {
    "\(route.provider) \(route.model), effort \(route.effort)"
  }

  private func describe(_ error: ConversationControlError) -> String {
    switch error {
    case .turnRunning: "a turn is running; switch the route once it ends, or press Esc to interrupt it"
    case .routing(.unknownRoute(let name)):
      "no route is named \(RuleText.bounded(name)); the routes are: "
        + maker.router.routes.map(\.name).joined(separator: ", ")
    case .routing(let error): "the route was not switched: \(error)"
    case .touchToolCannotBeAllowed(let tool):
      "\(RuleText.bounded(tool)) can require your presence, so no rule may allow it; it always asks"
    case .unknownTool(let tool):
      "no tool is named \(RuleText.bounded(tool)); the tools are: "
        + definitions.map(\.name).joined(separator: ", ")
    case .unknownArgument(let tool, let argument):
      "\(RuleText.bounded(tool)) takes no argument named \(RuleText.bounded(argument)); its arguments are: "
        + (definitions.first { $0.name.unicodeScalars.elementsEqual(tool.unicodeScalars) }?.parameters ?? [])
        .map(\.name).joined(separator: ", ")
    case .unfitArgumentValue(let tool, let argument, let value, let requirement):
      "no call to \(RuleText.bounded(tool)) can match \(RuleText.bounded(argument))=\(RuleText.bounded(RuleText.shown(value))): "
        + "\(RuleText.bounded(argument)) \(requirement)"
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
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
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
      let name = pair[..<equals].trimmingCharacters(in: .whitespacesAndNewlines)
      let value = pair[pair.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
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
    let arguments = rule.match.sorted { $0.key < $1.key }.map { name, value in "\(name)=" + shown(value) }
    return "\(rule.effect.rawValue) \(rule.tool)"
      + (arguments.isEmpty ? "" : "(\(arguments.joined(separator: ",")))")
  }

  /// `value` as JSON.
  static func shown(_ value: JSONValue) -> String {
    (try? value.encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "?"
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
