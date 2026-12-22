/// What a conversation reports while it answers.
public enum ConversationEvent: Equatable, Sendable {
  /// A piece of the model's text, untrusted like all of it.
  case text(String)
  /// A tool is about to run.
  case toolStarted(ToolCall)
  /// A call has its result, whether or not the tool ran.
  case toolFinished(ToolCall, summary: String)
  case notice(String)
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

/// A conversation between the operator and a model that can use tools, one turn at a time.
///
/// The history only grows: a response is added once it is complete, and every tool call in it is then answered.
/// No tool call is ever run a second time by the conversation itself.
public actor Conversation {
  private let system: String
  private let tools: [Tool]
  private let router: Router
  private var permissions: PermissionEngine
  private let approver: any Approver
  private let limits: TurnLimits
  private var turn: Task<Void, Never>?

  public private(set) var history: [ModelMessage] = []

  public init(
    system: String, tools: [Tool], router: Router, permissions: PermissionEngine, approver: any Approver,
    limits: TurnLimits = .init()
  ) {
    self.system = system
    self.tools = tools
    self.router = router
    self.permissions = permissions
    self.approver = approver
    self.limits = limits
  }

  /// Starts a turn with the operator's message. A message sent while a turn is running is refused. Cancelling the
  /// task that reads the events interrupts the turn.
  public func send(_ text: String) -> AsyncStream<ConversationEvent> {
    let (stream, events) = AsyncStream<ConversationEvent>.makeStream()
    guard turn == nil else {
      events.yield(.turnEnded(.failed("A turn is already running.")))
      events.finish()
      return stream
    }
    history.append(ModelMessage(role: .operator_, parts: [.text(text)]))
    let task = Task {
      let outcome = await run(into: events)
      turn = nil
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
    var continued = false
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
        history.append(response.message)
      }
      var results: [ContentPart] = []
      for requested in response.calls {
        calls += 1
        let answer = await answer(
          requested, overLimit: calls > limits.toolCalls, asked: response.stop == .toolUse, into: events)
        events.yield(.toolFinished(requested.call, summary: answer.summary))
        results.append(.toolResult(id: requested.call.id, content: answer.content, isError: answer.isError))
      }
      if !results.isEmpty { history.append(ModelMessage(role: .operator_, parts: results)) }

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
      case .pauseTurn:
        guard continued else {
          continued = true
          continue
        }
        events.yield(.notice("The response was cut off again, so it may be incomplete."))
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
    for try await event in router.stream(request, use: "conversation") {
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
      case .usage:
        break
      case .stop(let reason):
        response.stop = reason
        return response
      }
    }
    throw ProviderError.streamEnded
  }

  /// Runs `requested` if everything allows it, and says what to tell the model either way. `asked` is whether
  /// the response stopped to have its calls run.
  private func answer(
    _ requested: Response.Call, overLimit: Bool, asked: Bool,
    into events: AsyncStream<ConversationEvent>.Continuation
  ) async -> Answer {
    let call = requested.call
    if Task.isCancelled { return .interrupted }
    if overLimit {
      return .error("Not run: this turn reached its limit of tool calls.", summary: "over the limit")
    }
    if let reason = requested.invalid { return .invalidInput(reason) }
    if !asked { return .error("Not run: the response ended before asking for it.", summary: "not run") }
    guard let tool = tools.first(where: { $0.definition.name.isExactly(call.name) }) else {
      return .error("No tool has that name.", summary: "unknown tool")
    }
    if case .failure(let problem) = tool.definition.validate(call.input) {
      return .invalidInput(problem.message)
    }

    switch permissions.decide(call, definition: tool.definition) {
    case .allow:
      break
    case .deny:
      return .error("A permission rule denies this call.", summary: "denied by a rule")
    case .ask:
      let decision = await approver.approve(ApprovalRequest(call: call, definition: tool.definition))
      if Task.isCancelled { return .interrupted }
      switch decision {
      case .once:
        break
      case .session(let exactArguments):
        permissions.addSessionRule(for: call, exactArguments: exactArguments)
      case .decline:
        return .error("The operator declined this call.", summary: "declined")
      }
    }

    events.yield(.toolStarted(call))
    return Answer(await tool.handler.run(call.input))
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
    case nil: "the model request failed."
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

/// What the model is told about one call, and the operator in a few words.
private struct Answer {
  var content: String
  var isError: Bool
  var summary: String

  static let interrupted = error("Interrupted by the operator.", summary: "interrupted")

  static func error(_ content: String, summary: String) -> Answer {
    Answer(content: content, isError: true, summary: summary)
  }

  static func invalidInput(_ reason: String) -> Answer {
    error("Your tool input was not valid JSON for its schema: \(reason.bounded).", summary: "invalid input")
  }
}

extension Answer {
  init(_ outcome: ToolOutcome) {
    (content, isError) = outcome.toolResult
    summary =
      switch outcome {
      case .result: "done"
      case .refused: "refused"
      case .outcomeUnknown: "outcome unknown"
      }
  }
}
