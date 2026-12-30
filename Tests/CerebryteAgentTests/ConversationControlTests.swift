import CerebryteAgent
import Foundation
import Synchronization
import Testing

@Test(.timeLimit(.minutes(1))) func switchRouteChangesTheNextRequest() async throws {
  let provider = ScriptedProvider(turns: [done])
  let conversation = try routed(provider)

  try await conversation.switchRoute(to: "quick")
  _ = await events(of: conversation.send("hi"))

  #expect(provider.requests.map(\.route.name) == ["quick"])
  #expect(await conversation.conversationRoute.name == "quick")
  #expect(await conversation.routes.map(\.name) == ["default", "quick"])
}

@Test(.timeLimit(.minutes(1))) func switchRouteIsRefusedWhileATurnRuns() async throws {
  let conversation = try routed(StallingProvider())

  let stream = await conversation.send("hi")
  await #expect(throws: ConversationControlError.turnRunning) {
    try await conversation.switchRoute(to: "quick")
  }
  await conversation.interrupt()
  _ = await events(of: stream)

  #expect(await conversation.conversationRoute.name == "default")
}

@Test(.timeLimit(.minutes(1))) func unknownRouteIsARoutingError() async throws {
  let conversation = try routed(ScriptedProvider(turns: []))

  await #expect(throws: ConversationControlError.routing(.unknownRoute("nope"))) {
    try await conversation.switchRoute(to: "nope")
  }
}

/// The budget is named in words, one the client does not know not repeated, and its reset in the Mac's own time.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("device_day", "this device's daily model budget"),
    ("device_month", "this device's monthly model budget"),
    ("fleet_month", "the fleet's monthly model budget"), ("node_week", "a model budget of the fleet"),
  ])
func anExhaustedBudgetSaysWhichAndWhenItResets(budget: String, words: String) async throws {
  let resetsAt = Date(timeIntervalSince1970: 1_798_761_600)
  let provider = ScriptedProvider(
    turns: [[]], failAfter: [0: (0, .budgetExhausted(budget: budget, resetsAt: resetsAt))])
  let conversation = try routed(provider)

  let events = await events(of: conversation.send("hi"))

  let local = resetsAt.formatted(date: .abbreviated, time: .shortened)
  #expect(events.last == .turnEnded(.failed("\(words) has no room for the request until \(local).")))
  #expect(provider.requests.count == 1)
}

@Test(.timeLimit(.minutes(1))) func aRequestThatMayHaveStartedEndsTheTurnSayingSo() async throws {
  let provider = ScriptedProvider(turns: [[]], failAfter: [0: (0, .outcomeUnknown)])
  let conversation = try routed(provider)

  let events = await events(of: conversation.send("hi"))

  #expect(
    events.last
      == .turnEnded(.failed("the model gateway may have started the request, so it was not sent again.")))
  #expect(provider.requests.map(\.route.name) == ["default"])
}

@Test(.timeLimit(.minutes(1))) func fallbackIsReported() async throws {
  let provider = ScriptedProvider(
    turns: [[], [.textDelta("o"), .textDelta("k"), .stop(.endTurn)]], failAfter: [0: (0, .overloaded)])
  let conversation = try routed(provider)

  let events = await events(of: conversation.send("hi"))

  #expect(
    events == [
      .routeFellBack(from: "default", to: "quick"), .text("o"), .text("k"), .turnEnded(.completed),
    ])
}

@Test(.timeLimit(.minutes(1))) func sessionAllowForATouchToolIsRefused() async throws {
  let conversation = try conversation(ScriptedProvider(turns: []), extraTools: [touchTool])
  let allow = PermissionRule(effect: .allow, tool: "rotate", match: [:], source: .session)
  let file = PermissionRule(effect: .allow, tool: "rotate", match: [:], source: .file)
  let before = await conversation.rules

  await #expect(throws: ConversationControlError.touchToolCannotBeAllowed("rotate")) {
    try await conversation.addSessionRule(allow)
  }
  await #expect(throws: ConversationControlError.touchToolCannotBeAllowed("rotate")) {
    try await conversation.replaceFileRules([file])
  }
  #expect(await conversation.rules == before)

  try await conversation.addSessionRule(
    PermissionRule(effect: .deny, tool: "rotate", match: [:], source: .session))
}

@Test(.timeLimit(.minutes(1))) func ruleForAnUnknownToolIsRefused() async throws {
  let conversation = try conversation(ScriptedProvider(turns: []))
  let session = PermissionRule(effect: .deny, tool: "cancelJbo", match: [:], source: .session)
  let file = PermissionRule(effect: .deny, tool: "cancelJbo", match: [:], source: .file)
  let before = await conversation.rules

  await #expect(throws: ConversationControlError.unknownTool("cancelJbo")) {
    try await conversation.addSessionRule(session)
  }
  await #expect(throws: ConversationControlError.unknownTool("cancelJbo")) {
    try await conversation.replaceFileRules([file])
  }
  #expect(await conversation.rules == before)
}

/// A rule that matches an argument the tool does not have, or a value the argument can never take, could never
/// match a call, so a deny of it would deny nothing: it is refused, in the file and the session alike.
@Test(.timeLimit(.minutes(1))) func ruleNamingAnArgumentTheToolCannotBeGivenIsRefused() async throws {
  let conversation = try conversation(ScriptedProvider(turns: []))
  let before = await conversation.rules
  let refused: [([String: JSONValue], ConversationControlError)] = [
    (["jobid": .string(canceledJob)], .unknownArgument(tool: "cancelJob", argument: "jobid")),
    (
      ["job_id": .string(String(repeating: "a", count: 65))],
      .unfitArgumentValue(
        tool: "cancelJob", argument: "job_id", value: .string(String(repeating: "a", count: 65)),
        requirement: "must be at most 64 characters")
    ),
    (
      ["job_id": .integer(1)],
      .unfitArgumentValue(
        tool: "cancelJob", argument: "job_id", value: .integer(1), requirement: "must be a string")
    ),
  ]

  for (match, refusal) in refused {
    await #expect(throws: refusal) {
      try await conversation.addSessionRule(
        PermissionRule(effect: .deny, tool: "cancelJob", match: match, source: .session))
    }
    await #expect(throws: refusal) {
      try await conversation.replaceFileRules([
        PermissionRule(effect: .deny, tool: "cancelJob", match: match, source: .file)
      ])
    }
  }
  #expect(await conversation.rules == before)

  try await conversation.addSessionRule(
    PermissionRule(
      effect: .deny, tool: "cancelJob", match: ["job_id": .string(canceledJob)], source: .session))
}

@Test(.timeLimit(.minutes(1))) func replaceFileRulesKeepsSessionRules() async throws {
  let provider = ScriptedProvider(turns: [calling(cancelCall), done])
  let cancel = CountingHandler()
  let approver = RecordingApprover(.decline)
  let old = PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .file)
  let new = PermissionRule(effect: .ask, tool: "getJob", match: [:], source: .file)
  let session = PermissionRule(effect: .allow, tool: "cancelJob", match: [:], source: .session)
  let conversation = try conversation(provider, cancel: cancel, approver: approver, rules: [old])

  try await conversation.addSessionRule(session)
  try await conversation.replaceFileRules([new])
  _ = await events(of: conversation.send("go"))

  #expect(cancel.inputs == [cancelCall.input])
  #expect(approver.requests.isEmpty)
  let rules = await conversation.rules
  #expect(rules.filter { $0.source != .builtin } == [new, session])
}

@Test(.timeLimit(.minutes(1))) func replaceFileRulesTakesOnlyFileRules() async throws {
  let conversation = try conversation(ScriptedProvider(turns: []))
  let before = await conversation.rules

  try await conversation.replaceFileRules(before)

  #expect(await conversation.rules == before)
}

@Test(.timeLimit(.minutes(1))) func removedSessionRuleNoLongerDecides() async throws {
  let provider = ScriptedProvider(turns: [calling(cancelCall), done])
  let approver = RecordingApprover(.decline)
  let file = PermissionRule(effect: .ask, tool: "getJob", match: [:], source: .file)
  let conversation = try conversation(provider, approver: approver, rules: [file])
  // A rule added at run time is a session rule whatever source it was given.
  try await conversation.addSessionRule(
    PermissionRule(effect: .allow, tool: "cancelJob", match: [:], source: .file))
  let session = PermissionRule(effect: .allow, tool: "cancelJob", match: [:], source: .session)

  #expect(await conversation.removeSessionRule(file) == false)
  #expect(await conversation.removeSessionRule(session))
  #expect(await conversation.removeSessionRule(session) == false)
  _ = await events(of: conversation.send("go"))

  #expect(approver.requests.map(\.call) == [cancelCall])
}

@Test(.timeLimit(.minutes(1))) func resumedHistoryIsSentFirst() async throws {
  let provider = ScriptedProvider(turns: [done])
  let history = [
    ModelMessage(role: .operator_, parts: [.text("earlier")]),
    ModelMessage(
      role: .assistant, parts: [.text("answer")], providerContent: ["scripted": .string("kept")]),
  ]
  let conversation = try routed(provider, history: history, id: "resumed")

  _ = await events(of: conversation.send("again"))

  #expect(conversation.id == "resumed")
  #expect(
    provider.requests.map(\.messages)
      == [history + [ModelMessage(role: .operator_, parts: [.text("again")])]])
}

/// An interrupted turn and one at its limit both leave the history ending in results.
@Test(.timeLimit(.minutes(1))) func historyEndingInToolResultsIsResumed() throws {
  #expect(throws: Never.self) {
    try routed(ScriptedProvider(turns: []), history: [asked, calls, answered])
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    [asked, calls],
    [asked, calls, asked],
    [asked, calls, ModelMessage(role: .operator_, parts: [result("other")])],
    [asked, calls, ModelMessage(role: .assistant, parts: [result("r")])],
    [asked],
  ])
func historyWithAnUnansweredToolCallIsRefused(history: [ModelMessage]) {
  #expect(throws: ConversationError.unfinishedHistory) {
    try routed(ScriptedProvider(turns: []), history: history)
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    [reply],
    [answered, reply],
    [asked, reply, answered],
    [asked, calls, ModelMessage(role: .operator_, parts: [result("r"), result("other")])],
    [asked, calls, answered, reply, answered],
    [ModelMessage(role: .operator_, parts: [.toolCall(readCall)]), reply],
    [asked, ModelMessage(role: .assistant, parts: [.toolCall(readCall), .toolCall(readCall)]), answered],
  ])
func historyNoProviderWouldAcceptIsRefused(history: [ModelMessage]) {
  #expect(throws: ConversationError.unfinishedHistory) {
    try routed(ScriptedProvider(turns: []), history: history)
  }
}

@Test(.timeLimit(.minutes(1))) func onAppendSeesEveryMessageInOrder() async throws {
  let provider = ScriptedProvider(turns: [calling(readCall), done])
  let appended = Mutex<[ModelMessage]>([])
  let conversation = try routed(provider, onAppend: { message in appended.withLock { $0.append(message) } })

  _ = await events(of: conversation.send("status"))

  let history = await conversation.history
  #expect(history.map(\.role) == [.operator_, .assistant, .operator_, .assistant])
  #expect(appended.withLock { $0 } == history)
}

private let asked = ModelMessage(role: .operator_, parts: [.text("status")])
private let reply = ModelMessage(role: .assistant, parts: [.text("done")])
private let calls = ModelMessage(role: .assistant, parts: [.toolCall(readCall)])
private let answered = ModelMessage(role: .operator_, parts: [result("r")])

private func result(_ id: String) -> ContentPart {
  .toolResult(id: id, content: "null", isError: false)
}

private let touchTool: Tool = {
  var rotate = tool("rotate", .read, CountingHandler())
  rotate.definition.touchPossible = true
  return rotate
}()

/// A conversation with the routes "default", which falls back, and "quick".
private func routed(
  _ provider: any ModelProvider, history: [ModelMessage] = [], id: String = "c",
  onAppend: (@Sendable (ModelMessage) -> Void)? = nil
) throws -> Conversation {
  let config = RoutingConfig(
    routes: [
      "default": Route(name: "default", provider: "p", model: "m", effort: "low", fallback: "quick"),
      "quick": Route(name: "quick", provider: "p", model: "n", effort: "low"),
    ],
    use: ["conversation": "default"])
  return try Conversation(
    system: "system", tools: [tool("getJob", .read, CountingHandler())],
    router: Router(config: config, providers: ["p": provider]), permissions: PermissionEngine(rules: []),
    approver: RecordingApprover(.decline), history: history, onAppend: onAppend, id: id)
}

/// Holds whoever reaches it until it is opened.
private final class Gate: Sendable {
  let reached: AsyncStream<Void>
  private let arrived: AsyncStream<Void>.Continuation
  private let opened: AsyncStream<Void>
  private let opening: AsyncStream<Void>.Continuation

  init() {
    (reached, arrived) = AsyncStream.makeStream()
    (opened, opening) = AsyncStream.makeStream()
  }

  func pass() async {
    arrived.yield()
    for await _ in opened {}
  }

  func open() { opening.finish() }
}

private struct ApprovesThrough: Approver {
  let gate: Gate
  let recording: RecordingApprover

  func approve(_ request: ApprovalRequest) async -> ApprovalDecision {
    await gate.pass()
    return await recording.approve(request)
  }
}

private struct RunsThrough: ToolHandler {
  let gate: Gate
  let counting: CountingHandler

  func run(_ input: JSONValue) async -> ToolOutcome {
    await gate.pass()
    return await counting.run(input)
  }
}

/// A rule added while a call waits for its answer, or runs, leaves that call's decision as it was: it runs. The next
/// call is judged under the new rule, in the same response as the first.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func ruleEditedMidTurnAppliesFromTheNextCall(whileWaiting: Bool) async throws {
  let second = ToolCall(id: "d", name: "cancelJob", input: cancelCall.input)
  let provider = ScriptedProvider(turns: [calling(cancelCall, second), done])
  let gate = Gate()
  let cancel = CountingHandler()
  let approver = RecordingApprover(.once)
  let conversation = try conversation(
    provider, cancelHandler: whileWaiting ? cancel : RunsThrough(gate: gate, counting: cancel),
    approver: whileWaiting ? ApprovesThrough(gate: gate, recording: approver) : approver)

  let stream = await conversation.send("cancel both")
  var reached = gate.reached.makeAsyncIterator()
  await reached.next()
  try await conversation.addSessionRule(
    PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .session))
  gate.open()
  let events = await events(of: stream)

  #expect(cancel.inputs == [cancelCall.input])
  // Only the first call: the second is denied without asking.
  #expect(approver.requests.map(\.call) == [cancelCall])
  #expect(events.contains(.toolFinished(cancelCall, summary: "done (job \(canceledJob))")))
  #expect(events.contains(.toolFinished(second, summary: "denied by a rule")))
}
