import CerebryteAgent
import CerebryteTerminal
import Foundation
import Testing

@testable import cerebryte

private func request(
  summary: [String], effect: ToolDefinition.Effect = .signedChange, touchPossible: Bool = false
) -> ApprovalRequest {
  let tool = jobTool("cancelJob", effect, touchPossible: touchPossible, RecordingHandler())
  return ApprovalRequest(
    call: ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")])),
    definition: tool.definition, summary: summary)
}

private let choices = [
  "y  approve once", "a  approve for this session, with these arguments",
  "t  approve for this session, with any arguments", "n  decline", "s  show the exact request",
]

/// A loop with nothing to say, showing one approval, written at 0 on its clock, and the clock `waiting` on, by
/// default past the time a card takes no answer.
private func showing(
  _ request: ApprovalRequest, device: ScriptedTerminal = ScriptedTerminal(),
  waiting: Duration = .milliseconds(400)
) async throws -> (harness: LoopHarness, answer: ApprovalAnswer) {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []), device: device)
  #expect(await harness.loop.start())
  let answer = ApprovalAnswer()
  #expect(
    await harness.loop.handle(
      .approval(PendingApproval(request: request, signer: testSigner, answer: answer))))
  harness.clock.advance(by: waiting)
  return (harness, answer)
}

@Test(.timeLimit(.minutes(1))) func cardFieldsComeOnlyFromTheSummary() {
  let card = ApprovalPrompt.card(
    for: request(summary: ["job_id: \"x\u{1B}[2J\"", "note: \"a\nb\""]), signer: testSigner, width: 80)

  #expect(card.title == "Approve cancelJob?")
  #expect(
    card.fields == [
      ApprovalField(label: "tool", value: "cancelJob"),
      ApprovalField(label: "operation", value: "cancelJob"),
      ApprovalField(label: "signs as", value: "operator device-1"),
      ApprovalField(label: "argument", value: "job_id: \"x?[2J\""),
      ApprovalField(label: "argument", value: "note: \"a?b\""),
    ])
  #expect(card.choices == choices)
}

@Test(.timeLimit(.minutes(1))) func cardShowsAtMostTwelveFieldRowsAndOffersTheExactRequest() async throws {
  let short = (1...20).map { "argument_\($0): 1" }
  let capped = ApprovalPrompt.card(for: request(summary: short), signer: testSigner, width: 80)
  // The tool, the operation and the signer, then nine arguments.
  #expect(capped.fields.count == 12)
  #expect(capped.choices == ["… 11 more (press s to show the exact request)"] + choices)

  // A value wider than the card takes a row for each piece of it.
  let long = (1...5).map { "value_\($0): \"\(String(repeating: "v", count: 150))\"" }
  let wrapped = ApprovalPrompt.card(for: request(summary: long), signer: testSigner, width: 80)
  #expect(wrapped.fields.count == 6)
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
    ApprovalPrompt.card(for: touch, signer: testSigner, width: 80).choices == [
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
  #expect(await harness.read(Array("y".utf8), at: .zero))
  #expect(harness.device.output.contains("! typed ahead text discarded before the approval\n"))
  #expect(await harness.read("\u{1B}[200~y\u{1B}[201~"))
  #expect(await harness.read("\r"))
  #expect(answer.given == nil)

  #expect(await harness.read("y"))
  #expect(answer.given == .once)
}

/// A key read in the first 400 ms after the card is written is typeahead: the operator cannot have read it yet.
@Test(.timeLimit(.minutes(1))) func keysJustAfterTheCardAreTypeahead() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]), waiting: .milliseconds(100))

  #expect(await harness.read("y"))
  #expect(answer.given == nil)
  #expect(harness.device.output.contains("! typed ahead text discarded before the approval\n"))

  harness.clock.advance(by: .milliseconds(350))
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
  let approver = TerminalApprover(inbox: inbox, signer: testSigner)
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

/// The whole app over a scripted terminal, with a model that asks for one change and then answers.
private struct ChangeApp {
  let directory: JournalDirectory
  let handler = RecordingHandler()
  let provider: ScriptedProvider
  let device = ScriptedTerminal()
  let clock = HandClock()
  let running: Task<cerebryte.ExitStatus, Never>

  init() throws {
    directory = try JournalDirectory()
    let journal = try AuditJournal(path: directory.journalPath)
    let call = ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")]))
    provider = ScriptedProvider(turns: [
      [.toolCall(call), .stop(.toolUse)],
      [.textDelta("left alone"), .stop(.endTurn)],
    ])
    let inbox = TuiInbox()
    let conversation = try testConversation(
      ["p": provider], tools: [jobTool("cancelJob", .signedChange, handler)],
      approver: TerminalApprover(inbox: inbox, signer: testSigner), journal: journal)
    let app = TuiApp(
      device: device, inbox: inbox, conversation: conversation, commands: TestCommands(),
      clock: clock, clockOffsetWarningSeconds: 5)
    running = Task { await app.run() }
  }

  /// Types `key` at the card on the screen until it answers it, which `notice` then says, moving the clock on past
  /// the card's guard before each try: the test cannot tell when the app stamped the card, so a try can come early.
  func answer(_ key: String, saying notice: String) async -> Bool {
    let typeahead = "typed ahead text discarded"
    for _ in 0..<20 {
      clock.advance(by: .milliseconds(400))
      let discarded = device.output.components(separatedBy: typeahead).count
      device.type(key)
      let answered = await eventually {
        device.output.contains("! \(notice)\n")
          || device.output.components(separatedBy: typeahead).count > discarded
      }
      if answered, device.output.contains("! \(notice)\n") { return true }
    }
    return false
  }
}

@Test(.timeLimit(.minutes(1))) func declineSendsNothing() async throws {
  let app = try ChangeApp()
  let device = app.device

  try #require(await device.waitForOutput(containing: "❯ "))
  device.type("cancel it\r")
  try #require(await device.waitForOutput(containing: "╭"))
  try #require(await app.answer("n", saying: "declined"))
  try #require(await device.waitForOutput(containing: "⏺ left alone"))
  device.type("\u{04}")

  #expect(await app.running.value == .done)
  #expect(app.handler.inputs.isEmpty)
  let answered = app.provider.requests.last?.messages.last?.parts
  #expect(answered == [.toolResult(id: "1", content: "The operator declined this call.", isError: true)])
  let journaled = try String(contentsOfFile: app.directory.journalPath, encoding: .utf8)
  #expect(journaled.contains("\"decision\":\"declined\""))
  #expect(!journaled.contains("\"outcome\":\"started\""))
}

@Test(.timeLimit(.minutes(1))) func keyReadWhileTheCardIsBeingWrittenIsTypeahead() async throws {
  let app = try ChangeApp()
  let device = app.device
  device.holdWrite(containing: "╭")

  try #require(await device.waitForOutput(containing: "❯ "))
  device.type("cancel it\r")
  try #require(await eventually { device.isHoldingWrite && device.isWaitingForRead })
  let asked = device.readsAsked
  device.type("y")
  // Taken and stamped once the reader asks for the next read.
  try #require(await eventually { device.readsAsked > asked })
  device.releaseWrite()

  try #require(await device.waitForOutput(containing: "typed ahead text discarded before the approval"))
  #expect(app.handler.inputs.isEmpty)
  try #require(await app.answer("n", saying: "declined"))
  try #require(await device.waitForOutput(containing: "⏺ left alone"))
  device.type("\u{04}")
  #expect(await app.running.value == .done)
  #expect(app.handler.inputs.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func onlyAReadOfOneChoiceKeyAnswers() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))
  let cards = harness.device.output.components(separatedBy: "╭").count

  // Pasted without brackets: its t would approve for the session with any arguments.
  #expect(await harness.read("the text"))
  #expect(harness.device.output.contains("! press one key to answer\n"))
  #expect(await harness.read("sy"))
  #expect(answer.given == nil)
  #expect(harness.device.output.components(separatedBy: "╭").count == cards)

  #expect(await harness.read("y"))
  #expect(answer.given == .once)
}

@Test(.timeLimit(.minutes(1))) func resizeBelowTheFloorDeclinesTheCard() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))

  harness.device.resize(columns: 39, rows: 24)
  #expect(await harness.loop.handle(.resized))

  #expect(answer.given == .decline)
  let notice = Renderer(width: 39, color: false).render(
    .notice("terminal too narrow to approve; widen it and ask again"))
  #expect(harness.device.output.contains(notice))
}

@Test(.timeLimit(.minutes(1))) func escapeTypedBeforeTheCardIsIgnored() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))

  #expect(await harness.read(Array("\u{1B}".utf8), at: .zero))
  #expect(await harness.fire(.escape, after: .milliseconds(50)))
  #expect(answer.given == nil)

  #expect(await harness.read("y"))
  #expect(answer.given == .once)
}

@Test(.timeLimit(.minutes(1))) func controlCDeclinesTheCardAndControlDIsIgnored() async throws {
  var (harness, answer) = try await showing(request(summary: ["job_id: \"j\""]))

  #expect(await harness.read("\u{04}"))
  #expect(answer.given == nil)
  #expect(!harness.device.output.contains("press one key"))
  #expect(await harness.read("\u{03}"))
  #expect(answer.given == .decline)
}

@Test(.timeLimit(.minutes(1))) func changeCardsNameTheSigner() {
  let hostile = OperatorIdentity(kind: "operator", deviceID: "device\u{1B}[2J")
  let change = ApprovalPrompt.card(for: request(summary: []), signer: hostile, width: 80)
  #expect(change.fields.contains(ApprovalField(label: "signs as", value: "operator device?[2J")))

  let read = ApprovalPrompt.card(for: request(summary: [], effect: .read), signer: hostile, width: 80)
  #expect(!read.fields.contains { $0.label == "signs as" })
}

/// The signer's id can be as long as the roster allows: it takes one row, cut short, and the arguments stay on the
/// card. The exact request shows it whole.
@Test(.timeLimit(.minutes(1))) func longSignerTakesOneRowAndLeavesTheArgumentsVisible() throws {
  let deviceID = String(repeating: "d", count: 255)
  let signer = OperatorIdentity(kind: "operator", deviceID: deviceID)
  let arguments = ["job_id: \"j\"", "reason: \"tidy up\""]

  let card = ApprovalPrompt.card(for: request(summary: arguments), signer: signer, width: 40)

  #expect(card.fields.map(\.label) == ["tool", "operation", "signs as", "argument", "argument"])
  let signs = card.fields[2].value
  #expect(signs.hasPrefix("operator ddd") && signs.hasSuffix("d..."))
  let rows = Renderer(width: 40, color: false).render(.approval(card)).split(separator: "\n")
  let signsRow = try #require(rows.first { $0.contains("signs as") })
  #expect(rows.filter { $0.contains("signs as") }.count == 1)
  // The marker shows as itself, not as an escape.
  #expect(signsRow.contains("d...\""))
  #expect(!rows.contains { $0.contains("↪") })
  #expect(!card.choices.contains { $0.contains("more") })

  let exact = ApprovalPrompt.exactRequest(for: request(summary: arguments), signer: signer)
  #expect(exact.fields[2].value == "operator " + deviceID)
}
