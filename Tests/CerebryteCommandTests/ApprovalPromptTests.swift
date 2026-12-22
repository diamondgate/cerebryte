import CerebryteAgent
import CerebryteTerminal
import Foundation
import Testing

@testable import cerebryte

private func request(summary: [String], touchPossible: Bool = false) -> ApprovalRequest {
  let tool = jobTool("cancelJob", .signedChange, touchPossible: touchPossible, RecordingHandler())
  return ApprovalRequest(
    call: ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")])),
    definition: tool.definition, summary: summary)
}

private let choices = [
  "y  approve once", "a  approve for this session, with these arguments",
  "t  approve for this session, with any arguments", "n  decline", "s  show the exact request",
]

/// A loop with nothing to say, showing one approval.
private func showing(
  _ request: ApprovalRequest, device: ScriptedTerminal = ScriptedTerminal()
) async throws -> (harness: LoopHarness, answer: ApprovalAnswer) {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []), device: device)
  #expect(await harness.loop.start())
  let answer = ApprovalAnswer()
  #expect(await harness.loop.handle(.approval(PendingApproval(request: request, answer: answer))))
  return (harness, answer)
}

@Test(.timeLimit(.minutes(1))) func cardFieldsComeOnlyFromTheSummary() {
  let card = ApprovalPrompt.card(
    for: request(summary: ["job_id: \"x\u{1B}[2J\"", "note: \"a\nb\""]), width: 80)

  #expect(card.title == "Approve cancelJob?")
  #expect(
    card.fields == [
      ApprovalField(label: "tool", value: "cancelJob"),
      ApprovalField(label: "argument", value: "job_id: \"x?[2J\""),
      ApprovalField(label: "argument", value: "note: \"a?b\""),
    ])
  #expect(card.choices == choices)
}

@Test(.timeLimit(.minutes(1))) func cardShowsAtMostTwelveFieldRowsAndOffersTheExactRequest() async throws {
  let short = (1...20).map { "argument_\($0): 1" }
  let capped = ApprovalPrompt.card(for: request(summary: short), width: 80)
  #expect(capped.fields.count == 12)
  #expect(capped.choices == ["… 9 more (press s to show the exact request)"] + choices)

  // A value wider than the card takes a row for each piece of it.
  let long = (1...5).map { "value_\($0): \"\(String(repeating: "v", count: 150))\"" }
  let wrapped = ApprovalPrompt.card(for: request(summary: long), width: 80)
  #expect(wrapped.fields.count == 4)
  #expect(wrapped.choices.first == "… 2 more (press s to show the exact request)")

  var (harness, answer) = try await showing(request(summary: short))
  #expect(harness.loop.screen.cardDrawn)
  #expect(!harness.device.output.contains("argument_20"))
  #expect(await harness.read("s"))
  #expect(harness.device.output.contains("argument_20: 1"))
  #expect(answer.given == nil)
  #expect(await harness.read("y"))
  #expect(answer.given == .once)
}

@Test(.timeLimit(.minutes(1))) func touchToolsAreNeverOfferedForTheSession() async throws {
  let touch = request(summary: ["job_id: \"j\""], touchPossible: true)
  #expect(
    ApprovalPrompt.card(for: touch, width: 80).choices == [
      "y  approve once", "n  decline", "s  show the exact request",
    ])

  var (harness, answer) = try await showing(touch)
  #expect(await harness.read("a"))
  #expect(await harness.read("t"))
  #expect(answer.given == nil)
  #expect(await harness.read("y"))
  #expect(answer.given == .once)
}

@Test(.timeLimit(.minutes(1))) func choiceKeysGiveTheirDecisions() async throws {
  for (key, decision) in [
    ("y", ApprovalDecision.once), ("a", .session(exactArguments: true)),
    ("t", .session(exactArguments: false)),
    ("n", .decline),
  ] {
    var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))
    #expect(await harness.read(key))
    #expect(answer.given == decision)
  }
}

@Test(.timeLimit(.minutes(1))) func cardTakesOnlyCharacterKeysReadAfterIt() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))

  // Read before the card was drawn: typeahead.
  #expect(await harness.read(Array("y".utf8), beforeTheLastCard: true))
  #expect(await harness.read("\u{1B}[200~y\u{1B}[201~"))
  #expect(await harness.read("\r"))
  #expect(answer.given == nil)

  #expect(await harness.read("y"))
  #expect(answer.given == .once)
}

@Test(.timeLimit(.minutes(1))) func narrowTerminalDeclinesWithANotice() async throws {
  let (harness, answer) = try await showing(
    request(summary: ["job_id: \"j\""]), device: ScriptedTerminal(columns: 39))

  #expect(answer.given == .decline)
  let notice = Renderer(width: 39, color: false).render(
    .notice("terminal too narrow to approve; widen it and ask again"))
  #expect(harness.device.output.contains(notice))
  #expect(!harness.loop.screen.cardDrawn)
}

@Test(.timeLimit(.minutes(1))) func escapeDuringAnApprovalDeclinesIt() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))

  #expect(await harness.read("\u{1B}"))
  #expect(answer.given == nil)
  #expect(await harness.fire(.escape, after: .milliseconds(50)))
  #expect(answer.given == .decline)
}

@Test(.timeLimit(.minutes(1))) func cancelledApprovalReturnsDecline() async {
  let inbox = TuiInbox()
  let approver = TerminalApprover(inbox: inbox)
  let asked = request(summary: ["job_id: \"j\""])
  let waiting = Task { await approver.approve(asked) }
  var inputs = inbox.inputs.makeAsyncIterator()
  guard case .approval(let pending) = await inputs.next() else {
    Issue.record("no approval was posted")
    return
  }

  waiting.cancel()

  #expect(await waiting.value == .decline)
  guard case .approvalWithdrawn(let withdrawn) = await inputs.next() else {
    Issue.record("the approval was not withdrawn")
    return
  }
  #expect(withdrawn === pending.answer)
}

@Test(.timeLimit(.minutes(1))) func declineSendsNothing() async throws {
  let directory = try JournalDirectory()
  let journal = try AuditJournal(path: directory.journalPath)
  let handler = RecordingHandler()
  let call = ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")]))
  let provider = ScriptedProvider(turns: [
    [.toolCall(call), .stop(.toolUse)],
    [.textDelta("left alone"), .stop(.endTurn)],
  ])
  let device = ScriptedTerminal()
  let inbox = TuiInbox()
  let conversation = try testConversation(
    ["p": provider], tools: [jobTool("cancelJob", .signedChange, handler)],
    approver: TerminalApprover(inbox: inbox), journal: journal)
  let app = TuiApp(
    device: device, inbox: inbox, conversation: conversation, commands: TestCommands(),
    clock: HandClock(), clockOffsetWarningSeconds: 5)
  let running = Task { await app.run() }

  try #require(await device.waitForOutput(containing: "❯ "))
  device.type("cancel it\r")
  try #require(await device.waitForOutput(containing: "╭"))
  device.type("n")
  try #require(await device.waitForOutput(containing: "⏺ left alone"))
  device.type("\u{04}")

  #expect(await running.value == .done)
  #expect(handler.inputs.isEmpty)
  let answered = provider.requests.last?.messages.last?.parts
  #expect(answered == [.toolResult(id: "1", content: "The operator declined this call.", isError: true)])
  let journaled = try String(contentsOfFile: directory.journalPath, encoding: .utf8)
  #expect(journaled.contains("\"decision\":\"declined\""))
  #expect(!journaled.contains("\"outcome\":\"started\""))
}
