import CerebryteMetrics
import Foundation
import Logging
import Synchronization

/// What a conversation reports while it answers.
public enum ConversationEvent: Equatable, Sendable {
  /// A piece of the model's text, untrusted like all of it.
  case text(String)
  /// A tool is about to run. The call is the model's, without the defaults its tool fills in.
  case toolStarted(ToolCall)
  /// A call has its result, whether or not the tool ran. The call is the model's, as in `toolStarted`.
  case toolFinished(ToolCall, summary: String)
  case notice(String)
  /// The request's route could not answer, so another is answering. Once per model request, before anything
  /// that route sends.
  case routeFellBack(from: String, to: String)
  /// The last event of every turn.
  case turnEnded(TurnOutcome)
}

/// How a turn ended.
public enum TurnOutcome: Equatable, Sendable {
  case completed, interrupted
  /// The turn reached one of its limits, or a reply reached the model's output limit.
  case limitReached
  /// The model refused, for this category when it gave one.
  case refused(String?)
  case failed(String)
}

/// How much one turn may do before it is stopped.
public struct TurnLimits: Sendable {
  public var toolCalls: Int
  public var modelRequests: Int

  public init(toolCalls: Int = 25, modelRequests: Int = 10) {
    self.toolCalls = toolCalls
    self.modelRequests = modelRequests
  }
}

/// Why a conversation cannot be made.
public enum ConversationError: Error, Equatable {
  /// A tool changes state, and there is no journal to record its calls in.
  case journalRequired
  /// Two tools have this name, so that a call could not say which it means.
  case duplicateTool(String)
  /// The history to resume is not one a provider would accept, or ends in a message of the operator's that has
  /// no answer.
  case unfinishedHistory
}

/// Why a conversation cannot be changed as asked.
public enum ConversationControlError: Error, Equatable {
  case turnRunning
  case routing(RoutingConfigError)
  /// A rule would allow this tool, which can require the operator's presence.
  case touchToolCannotBeAllowed(String)
  /// A rule names this tool, and the conversation has none by that name.
  case unknownTool(String)
  /// A rule matches this argument, which the tool does not have.
  case unknownArgument(tool: String, argument: String)
  /// A rule matches an argument on a value no call can give it: the argument `requirement`, as "must be a string".
  case unfitArgumentValue(tool: String, argument: String, value: JSONValue, requirement: String)
}

extension PermissionRule {
  /// Why a conversation with the tools `definitions` refuses this rule; nil when it takes it. It must name one of
  /// them, must not allow one that can require the operator's presence, and must match only the tool's arguments,
  /// on values a call can give them: any other rule would match no call, so a deny of it would deny nothing.
  public func refusal(among definitions: [ToolDefinition]) -> ConversationControlError? {
    guard let definition = definitions.first(where: { $0.name.isExactly(tool) }) else {
      return .unknownTool(tool)
    }
    guard effect != .allow || !definition.touchPossible else { return .touchToolCannotBeAllowed(tool) }
    for (name, value) in match.sorted(by: { $0.key < $1.key }) {
      guard let parameter = definition.parameters.first(where: { $0.name.isExactly(name) }) else {
        return .unknownArgument(tool: tool, argument: name)
      }
      if let requirement = parameter.kind.unmetRequirement(of: value) {
        return .unfitArgumentValue(tool: tool, argument: name, value: value, requirement: requirement)
      }
    }
    return nil
  }
}

/// A conversation between the operator and a model that can use tools, one turn at a time.
///
/// The history only grows: a response is added once it is complete, and every tool call in it is then answered.
/// No tool call is ever run a second time by the conversation itself. Of the calls the permission rules judged,
/// those that changed state or were refused or declined are written to the journal. A change is written there
/// before it runs, and does not run if that fails.
public actor Conversation {
  private let system: String
  private let tools: [Tool]
  private var router: Router
  private var permissions: PermissionEngine
  private let approver: any Approver
  private let limits: TurnLimits
  private let journal: AuditJournal?
  private let metrics: AgentMetrics?
  private let logger: Logger
  /// Names this conversation in the journal.
  public nonisolated let id: String
  private let onAppend: (@Sendable (ModelMessage) -> Void)?
  private var turn: Task<Void, Never>?

  public private(set) var history: [ModelMessage]

  /// Refuses two tools of one name, and a tool that changes state without a `journal`: no change is run
  /// unrecorded. So is a `history` that cannot be resumed: see `isAnswered`.
  ///
  /// A resumed conversation is given its earlier `history` and `id`. `onAppend` is called with each message
  /// added after that, in order, on the conversation's actor, so it must not block.
  public init(
    system: String, tools: [Tool], router: Router, permissions: PermissionEngine, approver: any Approver,
    limits: TurnLimits = .init(), journal: AuditJournal? = nil, metrics: AgentMetrics? = nil,
    logger: Logger = Logger(label: "cerebryte.agent"), history: [ModelMessage] = [],
    onAppend: (@Sendable (ModelMessage) -> Void)? = nil, id: String = UUID().uuidString
  ) throws(ConversationError) {
    guard journal != nil || tools.allSatisfy({ $0.definition.effect != .signedChange }) else {
      throw .journalRequired
    }
    var names: Set<[Unicode.Scalar]> = []
    for name in tools.map(\.definition.name) {
      guard names.insert(Array(name.unicodeScalars)).inserted else { throw .duplicateTool(name) }
    }
    guard Self.isAnswered(history) else { throw .unfinishedHistory }
    self.system = system
    self.tools = tools
    self.router = router
    self.permissions = permissions
    self.approver = approver
    self.limits = limits
    self.journal = journal
    self.metrics = metrics
    self.logger = logger
    self.history = history
    self.onAppend = onAppend
    self.id = id
  }

  /// The route the next request takes.
  public var conversationRoute: Route { router.route(for: "conversation") }

  /// Every route there is, by name.
  public var routes: [Route] { router.routes }

  /// Makes the route `name` the conversation's. Refused while a turn is running.
  public func switchRoute(to name: String) throws(ConversationControlError) {
    guard turn == nil else { throw .turnRunning }
    do {
      try router.switchConversationRoute(to: name)
    } catch {
      throw .routing(error)
    }
  }

  /// Every permission rule in force, built-in ones first.
  public var rules: [PermissionRule] { permissions.rules }

  /// Puts the file rules among `rules` in place of the earlier ones. Built-in and session rules stay. Nothing
  /// changes when one of them is refused.
  public func replaceFileRules(_ rules: [PermissionRule]) throws(ConversationControlError) {
    for rule in rules where rule.source == .file {
      try check(rule)
    }
    permissions.replaceFileRules(rules)
  }

  /// Adds `rule` as a session rule.
  public func addSessionRule(_ rule: PermissionRule) throws(ConversationControlError) {
    try check(rule)
    permissions.addSessionRule(rule)
  }

  /// Whether there was such a session rule to remove.
  public func removeSessionRule(_ rule: PermissionRule) -> Bool {
    permissions.removeSessionRule(rule)
  }

  private func check(_ rule: PermissionRule) throws(ConversationControlError) {
    if let refusal = rule.refusal(among: tools.map(\.definition)) { throw refusal }
  }

  /// Whether a history can be resumed. It has to start with a message of the operator's. Tool calls are only in
  /// the model's messages, with a different id for each call of one message, and each has its result in the next
  /// message, which is the operator's. Every result answers a call of the message just before it. The last
  /// message is not text of the operator's, which would be waiting for an answer; results alone do not wait, as
  /// an interrupted turn and one at its limit both end in them.
  private static func isAnswered(_ history: [ModelMessage]) -> Bool {
    guard history.first?.role != .assistant else { return false }
    // The ids of the calls in the message before, by their exact scalars.
    var unanswered: Set<[Unicode.Scalar]> = []
    for message in history {
      var calls: Set<[Unicode.Scalar]> = []
      var results: Set<[Unicode.Scalar]> = []
      for part in message.parts {
        switch part {
        case .text:
          break
        case .toolCall(let call):
          guard message.role == .assistant, calls.insert(Array(call.id.unicodeScalars)).inserted else {
            return false
          }
        case .toolResult(let id, _, _):
          let answered = Array(id.unicodeScalars)
          guard message.role == .operator_, unanswered.contains(answered) else { return false }
          results.insert(answered)
        }
      }
      guard unanswered.isSubset(of: results) else { return false }
      unanswered = calls
    }
    let isWaiting =
      history.last.map { last in
        last.role == .operator_
          && last.parts.contains { part in
            if case .text = part { true } else { false }
          }
      } ?? false
    return unanswered.isEmpty && !isWaiting
  }

  private func append(_ message: ModelMessage) {
    history.append(message)
    onAppend?(message)
  }

  /// Starts a turn with the operator's message. A message sent while a turn is running is refused, and so is one
  /// with no visible character, which would stay in the history for every later request. Canceling the task that
  /// reads the events interrupts the turn.
  public func send(_ text: String) -> AsyncStream<ConversationEvent> {
    let (stream, events) = AsyncStream<ConversationEvent>.makeStream()
    guard turn == nil else {
      events.yield(.turnEnded(.failed("A turn is already running.")))
      events.finish()
      return stream
    }
    guard text.unicodeScalars.contains(where: { !$0.properties.isWhitespace && !$0.isHidden }) else {
      events.yield(.notice("An empty message is not sent."))
      events.yield(.turnEnded(.failed("The message is empty.")))
      events.finish()
      return stream
    }
    append(ModelMessage(role: .operator_, parts: [.text(text)]))
    let task = Task {
      let outcome = await run(into: events)
      turn = nil
      metrics?.turn(outcome)
      events.yield(.turnEnded(outcome))
      events.finish()
    }
    turn = task
    events.onTermination = { _ in task.cancel() }
    return stream
  }

  /// Stops the running turn. No tool starts afterwards.
  public func interrupt() {
    turn?.cancel()
  }

  private func run(into events: AsyncStream<ConversationEvent>.Continuation) async -> TurnOutcome {
    var requests = 0
    var calls = 0
    var retried = false
    while true {
      if Task.isCancelled { return .interrupted }
      guard requests < limits.modelRequests else { return .limitReached }
      requests += 1

      let response: Response
      do {
        response = try await respond(into: events)
      } catch {
        if Task.isCancelled { return .interrupted }
        let reason = Self.reason(for: error)
        events.yield(.notice("The response was lost and nothing in it was run: \(reason)"))
        return .failed(reason)
      }

      switch response.stop {
      case .refusal(let category):
        return .refused(category)
      case .schemaFailure:
        guard !retried else { return .failed("The model's response did not follow a tool's schema twice.") }
        retried = true
        events.yield(.notice("The response did not follow a tool's schema and was discarded. Retrying."))
        continue
      case .endTurn, .toolUse, .maxTokens, .pauseTurn:
        retried = false
      }

      if !response.message.parts.isEmpty || !response.message.providerContent.isEmpty {
        append(response.message)
      }
      var results: [ContentPart] = []
      for requested in response.calls {
        calls += 1
        let call = resolved(requested)
        let answer = await answer(
          requested, as: call, overLimit: calls > limits.toolCalls, asked: response.stop == .toolUse,
          into: events)
        await record(call, answer, into: events)
        events.yield(.toolFinished(requested.call, summary: answer.summary))
        results.append(.toolResult(id: call.id, content: answer.content, isError: answer.isError))
      }
      if !results.isEmpty { append(ModelMessage(role: .operator_, parts: results)) }

      if Task.isCancelled { return .interrupted }
      // Not resent: a request that ends in the model's own message is rejected.
      if response.stop == .maxTokens {
        events.yield(.notice("The reply reached the output limit; ask to continue if you need the rest."))
        return .limitReached
      }
      if calls > limits.toolCalls { return .limitReached }
      switch response.stop {
      case .toolUse where !results.isEmpty:
        continue
      // Not continued: the API continues a paused reply from a request that ends in it, which is rejected.
      case .pauseTurn:
        events.yield(
          .notice(
            "The model paused its reply, so it may be incomplete; ask to continue if you need the rest."))
        return .completed
      default:
        return .completed
      }
    }
  }

  /// One response from the model, complete up to its stop reason.
  private func respond(
    into events: AsyncStream<ConversationEvent>.Continuation
  ) async throws -> Response {
    let request = ModelRequest(
      system: system, messages: history, tools: tools.map(\.definition),
      route: router.route(for: "conversation"))
    var response = Response()
    let attempts = AttemptLog()
    var reportedFallback = false
    do {
      for try await event in router.stream(request, use: "conversation", onAttempt: attempts.add) {
        let tried = attempts.all
        if !reportedFallback, tried.count > 1, let first = tried.first, let last = tried.last {
          events.yield(.routeFellBack(from: first.route.name, to: last.route.name))
          reportedFallback = true
        }
        switch event {
        case .textDelta(let text):
          response.append(text)
          events.yield(.text(text))
        case .toolCall(let call):
          response.append(call, invalid: nil)
        case .invalidToolCall(let id, let name, let reason):
          response.append(ToolCall(id: id, name: name, input: .object([:])), invalid: reason)
        case .assistantContent(let provider, let content):
          response.message.providerContent[provider] = content
        case .usage(let usage):
          if let route = attempts.all.last?.route { metrics?.tokens(route: route.name, usage: usage) }
        case .stop(let reason):
          response.stop = reason
          attempts.count(as: ModelOutcomeLabel(reason), in: metrics)
          return response
        }
      }
      throw ProviderError.streamEnded
    } catch {
      // An interrupted request is not a failure of its provider.
      attempts.count(as: Task.isCancelled ? nil : .failed, in: metrics)
      if !Task.isCancelled, let route = attempts.all.last?.route {
        metrics?.providerError(provider: route.provider, reason: ProviderErrorLabel(error))
      }
      throw error
    }
  }

  /// `requested` with the input it runs with: as its tool resolves it, when it names a tool and its input fits.
  private func resolved(_ requested: Response.Call) -> ToolCall {
    let call = requested.call
    guard requested.invalid == nil,
      let tool = tools.first(where: { $0.definition.name.isExactly(call.name) }),
      case .success = tool.definition.validate(call.input)
    else { return call }
    return ToolCall(id: call.id, name: call.name, input: tool.resolve(call.input))
  }

  /// Runs `requested` as `call`, its input resolved, if everything allows it, and says what to tell the model
  /// either way. `asked` is whether the response stopped to have its calls run.
  private func answer(
    _ requested: Response.Call, as call: ToolCall, overLimit: Bool, asked: Bool,
    into events: AsyncStream<ConversationEvent>.Continuation
  ) async -> Answer {
    if Task.isCancelled { return .interrupted }
    if overLimit {
      return .error(
        "Not run: this turn reached its limit of tool calls.", summary: "over the limit", outcome: .refused)
    }
    if let reason = requested.invalid { return .invalidInput(reason) }
    if !asked {
      return .error(
        "Not run: the response ended before asking for it.", summary: "not run", outcome: .refused)
    }
    guard let tool = tools.first(where: { $0.definition.name.isExactly(call.name) }) else {
      return .error("No tool has that name.", summary: "unknown tool", outcome: .invalidInput)
    }
    if case .failure(let problem) = tool.definition.validate(requested.call.input) {
      return .invalidInput(problem.message)
    }

    var permission = Permission(.autoAllowed, by: "builtin", to: tool.definition.effect)
    switch permissions.decide(call, definition: tool.definition) {
    case .allow(let source):
      if let source { permission.source = source.journalName }
    case .deny(let source):
      permission.decision = .deniedByRule
      permission.source = source.journalName
      return .error("A permission rule denies this call.", summary: "denied by a rule", outcome: .denied)
        .decided(permission)
    case .ask:
      let decision = await approver.approve(
        ApprovalRequest(call: call, definition: tool.definition, given: requested.call.input))
      if Task.isCancelled { return .interrupted }
      permission.source = "prompt"
      switch decision {
      case .once:
        permission.decision = .approved
      case .session(let exactArguments):
        permission.decision = .approvedSession
        permissions.addSessionRule(for: call, exactArguments: exactArguments)
      case .decline:
        permission.decision = .declined
        return .error("The operator declined this call.", summary: "declined", outcome: .declined)
          .decided(permission)
      }
    }

    if permission.effect == .signedChange {
      do {
        try await journal?.record(entry(call, permission, outcome: "started"))
      } catch {
        auditFailed(.started, error)
        events.yield(.notice("The change was not made because the audit journal could not be written."))
        var answer = Answer.error(
          "The call was not run: audit journal unavailable.", summary: "audit journal unavailable",
          outcome: .refused)
        // The journal has just failed, so no line says that this did not run.
        answer.isJournalUnavailable = true
        return answer.decided(permission)
      }
    }

    events.yield(.toolStarted(requested.call))
    let started = ContinuousClock.now
    var answer = Answer(await tool.handler.run(call.input))
    answer.seconds = started.duration(to: .now).inSeconds
    if permission.effect == .signedChange, [ToolOutcomeLabel.ok, .outcomeUnknown].contains(answer.outcome),
      let jobID = Self.jobID(of: call, answer.result, unknown: answer.unknownJobID)
    {
      answer.summary += " (job \(jobID))"
    }
    return answer.decided(permission)
  }

  /// The job a call concerns: the one an unknown outcome named, or else the one its input or its result names.
  /// A submission names no job in its input: its result does.
  private static func jobID(of call: ToolCall, _ result: JSONValue?, unknown: String?) -> String? {
    if let unknown { return unknown }
    guard case .string(let named) = call.input["job_id"] ?? result?["job_id"] else { return nil }
    return named.asJobID
  }

  /// Counts one call, and journals what became of it if it changed state or was refused or declined.
  private func record(
    _ call: ToolCall, _ answer: Answer, into events: AsyncStream<ConversationEvent>.Continuation
  ) async {
    metrics?.toolCall(tool: call.name, outcome: answer.outcome, seconds: answer.seconds)
    guard let permission = answer.permission else { return }
    metrics?.approval(tool: call.name, decision: permission.decision)

    let changed = permission.effect == .signedChange && answer.seconds != nil
    let rejected = [.refused, .declined, .denied].contains(answer.outcome)
    guard changed || rejected, !answer.isJournalUnavailable else { return }
    do {
      try await journal?.record(
        entry(
          call, permission, outcome: answer.outcome.rawValue, result: answer.result,
          unknownJobID: answer.unknownJobID))
    } catch {
      auditFailed(.outcome, error)
      events.yield(
        .notice(
          changed && answer.outcome == .ok
            ? "The change was made, but its outcome could not be written to the audit journal."
            : "The call's outcome could not be written to the audit journal."))
    }
  }

  /// Counts a line the journal did not take and raises the alert for it: a warning under its token with
  /// `alert` `true`, counted, as every alert of the engine is.
  private func auditFailed(_ line: AuditLineLabel, _ error: any Error) {
    metrics?.auditWriteFailure(line: line)
    let alert = AlertLabel.tuiAuditWriteFailed
    metrics?.alert(alert)
    let reason = (error as? AuditJournalError)?.rawValue ?? "unknown"
    logger.warning(
      "\(alert.rawValue)", metadata: ["alert": "true", "line": "\(line.rawValue)", "reason": "\(reason)"])
  }

  private func entry(
    _ call: ToolCall, _ permission: Permission, outcome: String, result: JSONValue? = nil,
    unknownJobID: String? = nil
  ) -> AuditEntry {
    AuditEntry(
      time: Int64(Date().timeIntervalSince1970), conversation: id, tool: call.name, arguments: call.input,
      decision: permission.decision.rawValue, decisionSource: permission.source,
      jobID: Self.jobID(of: call, result, unknown: unknownJobID), outcome: outcome)
  }

  /// A fixed sentence for each failure: a provider's own words are not repeated.
  private static func reason(for error: any Error) -> String {
    switch error as? ProviderError {
    case .unreachable: "the model provider could not be reached."
    case .unauthorized: "the model provider did not accept the credential."
    case .rateLimited: "the model provider's rate limit was reached."
    case .overloaded: "the model provider is overloaded."
    case .badRequest: "the model provider rejected the request."
    case .noCredential: "there is no credential for the model provider."
    case .streamEnded: "the stream ended early."
    case .budgetExhausted(let budget, let resetsAt):
      "\(budgetName(budget)) has no room for the request until \(localTime(resetsAt))."
    case .outcomeUnknown: "the model gateway may have started the request, so it was not sent again."
    case nil: "the model request failed."
    }
  }

  /// When a budget resets, in the Mac's own time zone and words.
  private static func localTime(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
  }

  /// The budget a fleet's model gateway names, in words; one it names that the client does not know is not repeated.
  private static func budgetName(_ budget: String) -> String {
    switch budget {
    case "device_day": "this device's daily model budget"
    case "device_month": "this device's monthly model budget"
    case "fleet_month": "the fleet's monthly model budget"
    default: "a model budget of the fleet"
    }
  }
}

/// A response as it is put together from a provider's events.
private struct Response {
  struct Call {
    var call: ToolCall
    /// Why its input could not be read.
    var invalid: String?
  }

  var message = ModelMessage(role: .assistant, parts: [])
  var calls: [Call] = []
  var stop = StopReason.endTurn

  mutating func append(_ text: String) {
    if case .text(let earlier) = message.parts.last {
      message.parts[message.parts.count - 1] = .text(earlier + text)
    } else {
      message.parts.append(.text(text))
    }
  }

  mutating func append(_ call: ToolCall, invalid: String?) {
    message.parts.append(.toolCall(call))
    calls.append(Call(call: call, invalid: invalid))
  }
}

/// The routes tried for one response, in order, with when each was tried.
package final class AttemptLog: Sendable {
  package struct Attempt: Sendable {
    package var route: Route
    var start: ContinuousClock.Instant
  }

  private let attempts = Mutex<[Attempt]>([])

  package init() {}

  package var all: [Attempt] { attempts.withLock { $0 } }

  @Sendable package func add(_ route: Route) {
    attempts.withLock { $0.append(Attempt(route: route, start: .now)) }
  }

  /// Counts one response's requests: every route given up for the next as a fallback, and then the last one as
  /// `outcome` says, or not at all when that is nil.
  package func count(as outcome: ModelOutcomeLabel?, in metrics: AgentMetrics?) {
    let attempts = all
    let now = ContinuousClock.now
    for (index, attempt) in attempts.enumerated() {
      let isLast = index == attempts.count - 1
      guard let outcome = isLast ? outcome : .fallback else { continue }
      let end = isLast ? now : attempts[index + 1].start
      metrics?.modelRequest(
        route: attempt.route.name, provider: attempt.route.provider, outcome: outcome,
        seconds: attempt.start.duration(to: end).inSeconds)
    }
  }
}

/// What the permission rules, or the operator they asked, made of one call.
private struct Permission {
  var decision: ApprovalDecisionLabel
  /// The prompt, or where the rule came from.
  var source: String
  var effect: ToolDefinition.Effect

  init(_ decision: ApprovalDecisionLabel, by source: String, to effect: ToolDefinition.Effect) {
    self.decision = decision
    self.source = source
    self.effect = effect
  }
}

extension RuleSource {
  fileprivate var journalName: String {
    switch self {
    case .builtin: "builtin"
    case .file: "file"
    case .session: "session"
    }
  }
}

/// What the model is told about one call, and the operator in a few words, with what is counted and journaled.
private struct Answer {
  var content: String
  var isError: Bool
  var summary: String
  var outcome: ToolOutcomeLabel
  /// Nil for a call that the permission rules never judged.
  var permission: Permission?
  /// How long the tool ran; nil when it did not.
  var seconds: Double?
  /// What the tool returned, when it returned a result.
  var result: JSONValue?
  /// The job an unknown outcome concerned, when the tool named it.
  var unknownJobID: String?
  /// Whether the call was held back because the journal could not be written.
  var isJournalUnavailable = false

  static let interrupted = error(
    "Interrupted by the operator.", summary: "interrupted", outcome: .interrupted)

  static func error(_ content: String, summary: String, outcome: ToolOutcomeLabel) -> Answer {
    Answer(content: content, isError: true, summary: summary, outcome: outcome)
  }

  static func invalidInput(_ reason: String) -> Answer {
    error(
      "Your tool input was not valid JSON for its schema: \(reason.bounded).", summary: "invalid input",
      outcome: .invalidInput)
  }

  func decided(_ permission: Permission) -> Answer {
    var answer = self
    answer.permission = permission
    return answer
  }
}

extension Answer {
  init(_ toolOutcome: ToolOutcome) {
    (content, isError) = toolOutcome.toolResult
    switch toolOutcome {
    case .result(let value, _):
      (summary, outcome, result) = ("done", .ok, value)
    case .refused:
      (summary, outcome) = ("refused", .refused)
    case .outcomeUnknown:
      (summary, outcome, unknownJobID) = ("outcome unknown", .outcomeUnknown, toolOutcome.unknownJobID)
    }
  }
}
