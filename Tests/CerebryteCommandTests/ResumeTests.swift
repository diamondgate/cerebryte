import CerebryteAgent
import CerebryteMetrics
import CerebryteTerminal
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import cerebryte

/// A model that replays `turns`, under the name of the provider the built-in routes use.
private func model(_ turns: [[ModelEvent]]) -> ScriptedProvider {
  ScriptedProvider(id: "anthropic", turns: turns)
}

private func call(_ id: String, _ name: String, _ input: [String: JSONValue] = [:]) -> ModelEvent {
  .toolCall(ToolCall(id: id, name: name, input: .object(input)))
}

private func said(_ text: String) -> ModelMessage {
  ModelMessage(role: .operator_, parts: [.text(text)])
}

private func answered(_ text: String) -> ModelMessage {
  ModelMessage(role: .assistant, parts: [.text(text)])
}

private func submitted(_ scene: CommandScene, at coordinator: String) async throws -> String {
  try jobID(in: await scene.run(["submit"], at: coordinator).output)
}

/// The scene's transcripts, read as the tui reads them.
private func store(of scene: CommandScene) -> TranscriptStore {
  TranscriptStore(stateDirectory: scene.state.path, settings: TuiSettings(), clock: scene.clock)
}

private func transcriptPath(_ id: String, in scene: CommandScene) -> String {
  scene.state.file("\(TranscriptStore.directoryName)/\(id).jsonl")
}

/// Each line of the transcript `id`, as JSON.
private func lines(of id: String, in scene: CommandScene) throws -> [JSONValue] {
  try String(contentsOfFile: transcriptPath(id, in: scene), encoding: .utf8).split(separator: "\n").map {
    try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
  }
}

private func kinds(of id: String, in scene: CommandScene) throws -> [String] {
  try lines(of: id, in: scene).map { line in
    if case .string(let kind) = line["kind"] { kind } else { "" }
  }
}

/// Keeps `history` as a transcript of a conversation that answered on `route`, titled `title`, last written to
/// `age` seconds before the scene's clock says it is now; returns its id.
private func kept(
  _ history: [ModelMessage], route: String? = nil, title: String? = nil, age: TimeInterval = 60,
  in scene: CommandScene
) async throws -> String {
  let id = UUID().uuidString
  let writer = try store(of: scene).writer(for: id)
  if let route { writer.route(route) }
  for message in history { writer.append(message) }
  if let title { writer.title(title) }
  await writer.release()
  try FileManager.default.setAttributes(
    [.modificationDate: scene.clock.now().addingTimeInterval(-age)],
    ofItemAtPath: transcriptPath(id, in: scene))
  return id
}

private struct ApprovesOnce: Approver {
  func approve(_ request: ApprovalRequest) async -> ApprovalDecision { .once }
}

/// Declines once canceled, as the terminal's approver does.
private struct WaitsUntilCanceled: Approver {
  func approve(_ request: ApprovalRequest) async -> ApprovalDecision {
    try? await Task.sleep(for: .seconds(120))
    return .decline
  }
}

/// `cerebryte tui` with `arguments`, stopped before it takes the terminal: what it failed with, and whether it took
/// the terminal over.
private func refusal(_ arguments: [String], in scene: CommandScene) async throws -> (
  Failure, terminalTaken: Bool
) {
  let command = try TuiConversation.parse(["--state-directory", scene.state.path] + arguments)
  var environment = scene.environment(TestTerminal())
  let taken = Mutex(false)
  environment.openTerminal = { () throws(TerminalError) in
    taken.withLock { $0 = true }
    return ScriptedTerminal()
  }
  do throws(Failure) {
    try await command.converse(in: environment) { _ in model([]) }
  } catch {
    return (error, taken.withLock { $0 })
  }
  Issue.record("cerebryte tui ran")
  return (.local("ran"), taken.withLock { $0 })
}

@Suite(.timeLimit(.minutes(1)))
struct ResumeTests {
  /// The first request after `--continue` sends the earlier conversation as it was, the model's own content of each
  /// reply, thinking and its signature included, byte for byte.
  @Test(.timeLimit(.minutes(1))) func continueReplaysHistoryUnchanged() async throws {
    let scene = try await CommandScene()
    let thinking = JSONValue.array([
      .object([
        "type": .string("thinking"), "thinking": .string("Count the roster."),
        "signature": .string("c2lnbmVkIHRoaW5raW5n"),
      ]),
      .object([
        "type": .string("tool_use"), "id": .string("1"), "name": .string("listNodes"), "input": .object([:]),
      ]),
    ])
    let reply = JSONValue.array([.object(["type": .string("text"), "text": .string("Five nodes.")])])
    let first = model([
      [call("1", "listNodes"), .assistantContent(provider: "anthropic", thinking), .stop(.toolUse)],
      [.textDelta("Five nodes."), .assistantContent(provider: "anthropic", reply), .stop(.endTurn)],
    ])
    let second = model([[.textDelta("Still five."), .stop(.endTurn)]])
    try await serving(scene) { coordinator in
      let device = ScriptedTerminal(columns: 200)
      let tui = try await scene.tuiApp(provider: first, device: device, at: coordinator)
      device.type("how many nodes?\r")
      #expect(await device.waitForOutput(containing: "⏺ Five nodes.\n"))
      #expect(await tui.quit() == .done)

      let again = ScriptedTerminal(columns: 200)
      let resumed = try await scene.tuiApp(
        provider: second, device: again, at: coordinator, arguments: ["--continue"])
      #expect(
        await again.waitForOutput(
          containing: "! resumed \"how many nodes?\"; session rules are not restored\n"))
      again.type("and now?\r")
      #expect(await again.waitForOutput(containing: "⏺ Still five.\n"))
      #expect(await resumed.quit() == .done)
    }

    let earlier =
      try #require(first.requests.last).messages
      + [ModelMessage(role: .assistant, parts: [.text("Five nodes.")], providerContent: ["anthropic": reply])]
    let sent = try #require(second.requests.first)
    #expect(sent.messages == earlier + [said("and now?")])
    #expect(sent.system == first.requests[0].system)
    let replayed = try sent.messages.filter { $0.role == .assistant }.map {
      try JSONValue.object($0.providerContent).encoded()
    }
    let given = try [thinking, reply].map { try JSONValue.object(["anthropic": $0]).encoded() }
    #expect(replayed == given)
  }

  /// `--resume` lists the kept conversations newest first, by title made safe to show, and `/resume <n>` goes on
  /// with the one numbered `n`.
  @Test(.timeLimit(.minutes(1))) func resumeListsNewestFirst() async throws {
    let scene = try await CommandScene()
    var ids: [String] = []
    for (index, title) in ["oldest", "middle", "newest \u{1B}[2J\u{202E}"].enumerated() {
      ids.append(
        try await kept(
          [said("\(title)?"), answered("Yes.")], title: title, age: Double(300 - index * 100), in: scene))
    }
    let provider = model([[.textDelta("Back to the middle."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--resume"])
      #expect(await device.waitForOutput(containing: "! /resume <n> goes on with conversation n\n"))
      device.type("/resume 2\r")
      #expect(
        await device.waitForOutput(containing: "! resumed \"middle\"; session rules are not restored\n"))
      device.type("go on\r")
      #expect(await device.waitForOutput(containing: "⏺ Back to the middle.\n"))
      #expect(await tui.quit() == .done)
    }

    let listed = ["\"newest ?[2J?\"", "\"middle\"", "\"oldest\""].enumerated().map { index, title in
      let date = scene.clock.now().addingTimeInterval(-Double(100 + index * 100)).formatted(.iso8601)
      return "! \(index + 1)  \(title)  (\(date))\n"
    }
    let positions = try listed.map { try #require(device.output.range(of: $0)).lowerBound }
    #expect(positions == positions.sorted())
    #expect(!device.output.contains("newest \u{1B}"))
    #expect(provider.requests.first?.messages == [said("middle?"), answered("Yes."), said("go on")])
    #expect(try store(of: scene).load(ids[1]).history.count == 4)
  }

  /// A conversation approved "for this session" before is resumed with no session rule, so the same call asks
  /// again.
  @Test(.timeLimit(.minutes(1))) func sessionRulesAreNotRestored() async throws {
    let scene = try await CommandScene()
    try await serving(scene) { coordinator in
      let jobs = [try await submitted(scene, at: coordinator), try await submitted(scene, at: coordinator)]
      let first = model([
        [call("1", "cancelJob", ["job_id": .string(jobs[0])]), .stop(.toolUse)],
        [.textDelta("Canceled."), .stop(.endTurn)],
      ])
      let device = ScriptedTerminal(columns: 200)
      let tui = try await scene.tuiApp(provider: first, device: device, at: coordinator)
      device.type("cancel the first\r")
      try #require(await tui.waitForCard("cancelJob"))
      device.type("t")
      #expect(await device.waitForOutput(containing: "⏺ Canceled.\n"))
      #expect(await tui.quit() == .done)

      let second = model([
        [call("2", "cancelJob", ["job_id": .string(jobs[1])]), .stop(.toolUse)],
        [.textDelta("Canceled too."), .stop(.endTurn)],
      ])
      let again = ScriptedTerminal(columns: 200)
      let resumed = try await scene.tuiApp(
        provider: second, device: again, at: coordinator, arguments: ["--continue"])
      again.type("/permissions\r")
      #expect(await again.waitForOutput(containing: "! 8  ask cancelJob  (built-in)\n"))
      again.type("and the second\r")
      try #require(await resumed.waitForCard("cancelJob"))
      again.type("y")
      #expect(await again.waitForOutput(containing: "⏺ Canceled too.\n"))
      #expect(await resumed.quit() == .done)

      #expect(!again.output.contains("(session"))
      #expect(try resumed.journal.map(\.decision).suffix(2) == ["approved", "approved"])
    }
  }

  /// A transcript that does not load is refused with why, before anything is sent, and the tui goes on with a new
  /// conversation, leaving the transcript as it was.
  @Test(.timeLimit(.minutes(1))) func damagedTranscriptStartsFresh() async throws {
    let scene = try await CommandScene()
    let id = try await kept([said("what is running?"), answered("Nothing.")], route: "default", in: scene)
    let path = transcriptPath(id, in: scene)
    let file = try #require(FileHandle(forWritingAtPath: path))
    try file.seekToEnd()
    try file.write(contentsOf: Data(#"{"kind":"operator","message":"#.utf8))
    try file.close()
    let damaged = try #require(FileManager.default.contents(atPath: path))
    try FileManager.default.setAttributes([.modificationDate: scene.clock.now()], ofItemAtPath: path)

    let provider = model([[.textDelta("A new start."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--continue"])
      #expect(
        await device.waitForOutput(
          containing: "! not resumed: line 4 of it is damaged; this is a new conversation\n"))
      device.type("hello\r")
      #expect(await device.waitForOutput(containing: "⏺ A new start.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(provider.requests.map(\.messages) == [[said("hello")]])
    #expect(FileManager.default.contents(atPath: path) == damaged)
    let newer = try store(of: scene).list(limit: 20).map(\.id).filter { $0 != id }
    #expect(
      try newer.map { try store(of: scene).load($0).history } == [[said("hello"), answered("A new start.")]])
  }

  @Test(.timeLimit(.minutes(1))) func continueAndResumeTogetherIsUsage() async throws {
    let scene = try await CommandScene()
    let terminal = TestTerminal()
    var environment = scene.environment(terminal)
    let taken = Mutex(false)
    environment.openTerminal = { () throws(TerminalError) in
      taken.withLock { $0 = true }
      return ScriptedTerminal()
    }

    let status = await Cerebryte.run(
      ["tui", "--continue", "--resume", "--state-directory", scene.state.path], in: environment)

    #expect(status == 2)
    #expect(terminal.error.contains("--continue and --resume cannot be used together: use one."))
    #expect(!taken.withLock { $0 })
  }

  /// When the summary route gives no title, the title is the operator's first message, on one line, cut to 60
  /// characters.
  @Test(.timeLimit(.minutes(1))) func titleFallsBackToFirstMessage() async throws {
    let scene = try await CommandScene()
    let asked = "which of my jobs failed overnight,   and on which nodes did they run before they failed?"
    let provider = model([[.textDelta("Two failed."), .stop(.endTurn)]])
    let titles = model([])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(provider: provider, device: device, at: coordinator, titles: titles)
      device.type(asked + "\r")
      #expect(await device.waitForOutput(containing: "⏺ Two failed.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(titles.requests.count == 1)
    let id = try #require(try store(of: scene).list(limit: 1).first?.id)
    #expect(
      try store(of: scene).load(id).title == "which of my jobs failed overnight, and on which nodes did th")
  }

  /// A title request that fails, or whose stream ends before its stop reason, counts as a conversation's does.
  @Test(.timeLimit(.minutes(1)), arguments: [[], [[ModelEvent.textDelta("Jobs")]]])
  func failedTitleRequestIsCounted(turns: [[ModelEvent]]) async throws {
    let scene = try await CommandScene()
    let provider = model([[.textDelta("Two failed."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, titles: model(turns))
      device.type("what failed?\r")
      #expect(await device.waitForOutput(containing: "⏺ Two failed.\n"))
      #expect(await eventually { (try? store(of: scene).list(limit: 1).first?.title) != nil })
      device.type("/stats\r")
      #expect(
        await device.waitForOutput(
          containing: "! tui_provider_errors_total{provider=anthropic,reason=stream_ended} 1\n"))
      #expect(
        await device.waitForOutput(
          containing: "! tui_model_requests_total{outcome=failed,provider=anthropic,route=quick} 1\n"))
      #expect(await tui.quit() == .done)
    }
  }

  /// The title request on the summary route holds the operator's first message and the model's first text, and
  /// nothing else: no tools, no tool result. What it answers is kept on one line, made safe, at most 60 characters.
  @Test(.timeLimit(.minutes(1))) func titleIsAskedOfTheSummaryRouteWithTheFirstExchangeOnly() async throws {
    let scene = try await CommandScene()
    let provider = model([
      [.textDelta("Looking."), call("1", "listNodes"), .stop(.toolUse)],
      [.textDelta("Five nodes."), .stop(.endTurn)],
    ])
    let named = "  Counting\nthe \u{1B}]0;owned\u{07}nodes " + String(repeating: "and more ", count: 10)
    let titles = model([[.textDelta(named), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(provider: provider, device: device, at: coordinator, titles: titles)
      device.type("how many nodes?\r")
      #expect(await device.waitForOutput(containing: "⏺ Five nodes.\n"))
      #expect(await eventually { (try? store(of: scene).list(limit: 1).first?.title) != nil })
      // Counted as the conversation's requests are.
      device.type("/stats\r")
      #expect(
        await device.waitForOutput(
          containing: "! tui_model_requests_total{outcome=completed,provider=anthropic,route=quick} 1\n"))
      #expect(await tui.quit() == .done)
    }

    let request = try #require(titles.requests.first)
    #expect(request.route.name == "quick")
    #expect(request.tools.isEmpty)
    #expect(request.system == ConversationTitle.system)
    let sent = try JSONDecoder().decode(
      JSONValue.self,
      from: AnthropicRequest.make(
        request, credential: Credential(kind: .apiKey("fake-\(UUID().uuidString)"), source: "test")
      ).body)
    #expect(sent["tools"] == nil)
    #expect(sent["tool_choice"] == nil)
    #expect(
      request.messages == [
        said("<operator_message>\nhow many nodes?\n</operator_message>\n<reply>\nLooking.\n</reply>")
      ])
    let id = try #require(try store(of: scene).list(limit: 1).first?.id)
    let title = try #require(try store(of: scene).load(id).title)
    #expect(title == "Counting the ?]0;owned?nodes and more and more and more and")
  }

  /// Two requests that failed leave two of the operator's messages unanswered. `--continue` leaves both out of the
  /// history it sends, and puts them back in the input, joined by a blank line; until one is sent, they stay in the
  /// transcript for the next resume.
  @Test(.timeLimit(.minutes(1))) func everyUnansweredMessageGoesBackToTheInput() async throws {
    let scene = try await CommandScene()
    let failing = model([])
    let notice = "! your last 2 messages had no answer, so they are back in the input\n"
    let provider = model([[.textDelta("Answered both."), .stop(.endTurn)]])
    try await serving(scene) { coordinator in
      let device = ScriptedTerminal(columns: 200)
      let tui = try await scene.tuiApp(provider: failing, device: device, at: coordinator)
      for (index, text) in ["first?", "second?"].enumerated() {
        device.type(text + "\r")
        #expect(await eventually { failing.requests.count == index + 1 })
        #expect(
          await eventually {
            device.output.components(separatedBy: "The response was lost").count == index + 2
          })
      }
      #expect(await tui.quit() == .done)

      // Quit before sending: nothing is withdrawn yet.
      let unsent = ScriptedTerminal(columns: 200)
      let looked = try await scene.tuiApp(
        provider: model([]), device: unsent, at: coordinator, arguments: ["--continue"])
      #expect(await unsent.waitForOutput(containing: notice))
      // Ctrl-C clears the input, so that `/quit` is typed into an empty one.
      unsent.type("\u{03}")
      #expect(await looked.quit() == .done)

      let again = ScriptedTerminal(columns: 200)
      let resumed = try await scene.tuiApp(
        provider: provider, device: again, at: coordinator, arguments: ["--continue"])
      #expect(await again.waitForOutput(containing: notice))
      again.type("\r")
      #expect(await again.waitForOutput(containing: "⏺ Answered both.\n"))
      #expect(await resumed.quit() == .done)
    }

    #expect(provider.requests.map(\.messages) == [[said("first?\n\nsecond?")]])
    let id = try #require(try store(of: scene).list(limit: 1).first?.id)
    #expect(
      try store(of: scene).load(id).history == [said("first?\n\nsecond?"), answered("Answered both.")])
    #expect(try kinds(of: id, in: scene).filter { $0 == "withdrawn" }.count == 1)
  }

  /// Unanswered messages too long, together, for the input are not resumed without: the conversation is left as it
  /// is kept, nothing in it is withdrawn, and a new one starts.
  @Test(.timeLimit(.minutes(1))) func unansweredTooLongForTheInputIsNotResumed() async throws {
    let scene = try await CommandScene()
    let half = LineEditor.maximumInputBytes / 2
    let unanswered = [said(String(repeating: "a", count: half)), said(String(repeating: "b", count: half))]
    let history = [said("what is running?"), answered("Nothing.")] + unanswered
    let id = try await kept(history, in: scene)
    let before = try #require(FileManager.default.contents(atPath: transcriptPath(id, in: scene)))
    let provider = model([[.textDelta("A new start."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--continue"])
      #expect(
        await device.waitForOutput(
          containing:
            "! not resumed: your last 2 messages had no answer, and they are too long to put back in "
            + "the input; this is a new conversation\n"))
      device.type("hello\r")
      #expect(await device.waitForOutput(containing: "⏺ A new start.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(!device.output.contains("back in the input\n"))
    #expect(provider.requests.map(\.messages) == [[said("hello")]])
    #expect(FileManager.default.contents(atPath: transcriptPath(id, in: scene)) == before)
    #expect(try store(of: scene).load(id).history == history)
  }

  /// A transcript a signal left with calls that have no results resumes without them, and is cut back to match, so
  /// that what is said next can be resumed in turn.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func callsWithoutResultsAreLeftOutOfAResume(afterResults: Bool) async throws {
    let scene = try await CommandScene()
    let asking = { (id: String) in
      ModelMessage(
        role: .assistant, parts: [.toolCall(ToolCall(id: id, name: "listNodes", input: .object([:])))])
    }
    let result = { (id: String) in
      ModelMessage(role: .operator_, parts: [.toolResult(id: id, content: "{}", isError: false)])
    }
    let answeredCalls = afterResults ? [asking("1"), result("1")] : []
    let id = try await kept(
      [said("what runs?")] + answeredCalls + [asking("2"), result("2")], route: "default", in: scene)
    // The last line, the results of the second call, never written.
    let path = transcriptPath(id, in: scene)
    let written = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").dropLast()
    let file = try #require(FileHandle(forWritingAtPath: path))
    try file.truncate(atOffset: 0)
    try file.write(contentsOf: Data(written.map { $0 + "\n" }.joined().utf8))
    try file.close()

    let provider = model([[.textDelta("Five nodes."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--continue"])
      #expect(
        await device.waitForOutput(
          containing:
            "! its last tool calls had no results kept, so they are left out; "
            + "tui-audit.jsonl records any change they made\n"))
      #expect(
        await device.waitForOutput(
          containing: "! notice tui_transcript_cut changes_state=false messages=1\n"))
      #expect(!device.output.contains("no result is known"))
      // The unanswered message is back in the input.
      device.type(afterResults ? "and now?\r" : "\r")
      #expect(await device.waitForOutput(containing: "⏺ Five nodes.\n"))
      #expect(await tui.quit() == .done)
    }

    let sent = [said("what runs?")] + answeredCalls + (afterResults ? [said("and now?")] : [])
    #expect(provider.requests.first?.messages == sent)
    #expect(try store(of: scene).load(id).history == sent + [answered("Five nodes.")])
  }

  /// A resumed conversation is shown again above the input as it was shown before, made safe for the terminal:
  /// what each side said, and a line for each call, which says only whether its result was an error.
  @Test(.timeLimit(.minutes(1)), arguments: ["--continue", "--resume"])
  func resumedConversationIsShownAgain(flag: String) async throws {
    let scene = try await CommandScene()
    let calls = ModelMessage(
      role: .assistant,
      parts: [
        .text(""), .text("Looking\u{1B}[2J."),
        .toolCall(ToolCall(id: "1", name: "listNodes", input: .object([:]))),
        .toolCall(ToolCall(id: "2", name: "getJob", input: .object(["job_id": .string("j\u{9B}1")]))),
      ])
    let results = ModelMessage(
      role: .operator_,
      parts: [
        .toolResult(id: "1", content: "nodes-content", isError: false),
        .toolResult(id: "2", content: "job-content", isError: true),
      ])
    _ = try await kept(
      [said("how many\u{202E} nodes?"), calls, results, answered("Five nodes.")], in: scene)
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: model([]), device: device, at: coordinator, arguments: [flag])
      if flag == "--resume" {
        #expect(await device.waitForOutput(containing: "! /resume <n> goes on with conversation n\n"))
        device.type("/resume 1\r")
      }
      #expect(await device.waitForOutput(containing: "! resumed a conversation with no title;"))
      #expect(await tui.quit() == .done)
    }

    let output = device.output
    let shown = [
      "> how many? nodes?\n", "⏺ Looking?[2J.\n", "● listNodes() → done\n", "● getJob(job_id: j?1) → error\n",
      "⏺ Five nodes.\n",
    ]
    let positions = try shown.map { try #require(output.range(of: $0), "\($0)").lowerBound }
    #expect(positions == positions.sorted())
    // As when it was said: empty text prints no line.
    #expect(!output.contains("⏺ \n"))
    #expect(!output.contains("nodes-content") && !output.contains("job-content"))
    #expect(!output.contains("\u{1B}[2J") && !output.contains("\u{9B}") && !output.contains("\u{202E}"))
    // At startup it is above the first input area drawn.
    if flag == "--continue" {
      #expect(try #require(positions.last) < #require(output.range(of: "❯ ")).lowerBound)
    }
  }

  /// A call that may have changed something is named when it is left out, so that the operator looks before asking
  /// for it again; each such tool once.
  @Test(.timeLimit(.minutes(1))) func changeWithoutAResultIsSaidToBeUnknown() async throws {
    let scene = try await CommandScene()
    let calls = ModelMessage(
      role: .assistant,
      parts: ["listNodes", "submitDiagnostic", "submitDiagnostic"].enumerated().map { index, name in
        .toolCall(ToolCall(id: "\(index)", name: name, input: .object([:])))
      })
    // A release cuts such a call off, so it is written after one, as a signal would have left it.
    let id = try await kept([said("submit one")], route: "default", in: scene)
    let asked = try String(contentsOfFile: transcriptPath(id, in: scene), encoding: .utf8)
    let writer = try store(of: scene).writer(for: id)
    writer.append(calls)
    await writer.flush()
    let unfinished = try String(contentsOfFile: transcriptPath(id, in: scene), encoding: .utf8)
    await writer.release()
    #expect(try String(contentsOfFile: transcriptPath(id, in: scene), encoding: .utf8) == asked)
    try Data(unfinished.utf8).write(to: URL(fileURLWithPath: transcriptPath(id, in: scene)))
    try #require(chmod(transcriptPath(id, in: scene), 0o600) == 0)

    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: model([]), device: device, at: coordinator, arguments: ["--continue"])
      #expect(
        await device.waitForOutput(
          containing:
            "! no result is known for submitDiagnostic: check with cerebryte jobs or cerebryte status <job id> "
            + "before asking again\n"))
      #expect(
        await device.waitForOutput(
          containing: "! notice tui_transcript_cut changes_state=true messages=1\n"))
      // Ctrl-C clears the input, so that `/quit` is typed into an empty one.
      device.type("\u{03}")
      #expect(await tui.quit() == .done)
    }
  }

  /// `/clear` and `/resume <n>` let go of the transcript of the conversation they leave before the next goes on, so
  /// that another tui can take it up at once, even while a child being started still has a copy of its descriptor,
  /// and each conversation's messages go to its own transcript.
  @Test(.timeLimit(.minutes(1)), arguments: ["/clear", "/resume 1"])
  func leavingAConversationLetsGoOfItsTranscript(command: String) async throws {
    let scene = try await CommandScene()
    let other = try await kept([said("what is running?"), answered("Nothing.")], age: 600, in: scene)
    let provider = model([
      [.textDelta("First."), .stop(.endTurn)], [.textDelta("Second."), .stop(.endTurn)],
    ])
    let device = ScriptedTerminal(columns: 200)
    let left = Mutex<String?>(nil)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(provider: provider, device: device, at: coordinator)
      device.type("one\r")
      #expect(await device.waitForOutput(containing: "⏺ First.\n"))
      #expect(await eventually { (try? store(of: scene).list(limit: 2).count) == 2 })
      let id = try #require(try store(of: scene).list(limit: 2).map(\.id).first { $0 != other })
      left.withLock { $0 = id }
      let copy = try copyOfWriterDescriptor(of: transcriptPath(id, in: scene))
      defer { close(copy) }
      if command == "/clear" {
        device.type("/clear\r")
        #expect(await device.waitForOutput(containing: "! a new conversation;"))
      } else {
        device.type("/resume\r")
        #expect(await device.waitForOutput(containing: "! /resume <n> goes on with conversation n\n"))
        device.type("/resume 1\r")
        #expect(await device.waitForOutput(containing: "! resumed a conversation with no title;"))
      }
      // Taken up while the tui still runs.
      let taken = try store(of: scene).writer(for: id)
      await taken.release()
      device.type("two\r")
      #expect(await device.waitForOutput(containing: "⏺ Second.\n"))
      #expect(await tui.quit() == .done)
    }

    let id = try #require(left.withLock { $0 })
    #expect(try store(of: scene).load(id).history == [said("one"), answered("First.")])
    let next =
      command == "/clear"
      ? try #require(try store(of: scene).list(limit: 3).map(\.id).first { $0 != id && $0 != other }) : other
    let earlier = command == "/clear" ? [] : [said("what is running?"), answered("Nothing.")]
    #expect(try store(of: scene).load(next).history == earlier + [said("two"), answered("Second.")])
  }

  /// An answer a card was given is kept; a call canceled at its card was answered by no one, so nothing is kept of
  /// it but the call.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func approvalIsKeptUnlessItsCallWasCanceled(canceled: Bool) async throws {
    let state = try TemporaryDirectory()
    let store = TranscriptStore(
      stateDirectory: state.path, settings: TuiSettings(), clock: ManualClock(1_000))
    let id = UUID().uuidString
    let writer = try store.writer(for: id)
    let transcript = ConversationTranscript(
      writer: writer, route: "default", resumed: false, titled: true, withdrawing: 0)
    transcript.append(said("cancel it"))
    let approver = TranscribingApprover(
      approver: canceled ? WaitsUntilCanceled() : ApprovesOnce(), transcript: transcript)
    let tool = jobTool("cancelJob", .signedChange, RecordingHandler())
    let request = ApprovalRequest(
      call: ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")])),
      definition: tool.definition, summary: [])
    let asking = Task { await approver.approve(request) }
    if canceled { asking.cancel() }
    #expect(await asking.value == (canceled ? .decline : .once))
    await transcript.release()

    let kinds = try String(contentsOfFile: state.file("transcripts/\(id).jsonl"), encoding: .utf8)
      .split(separator: "\n").map { line in
        if case .string(let kind) = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))["kind"] {
          kind
        } else {
          ""
        }
      }
    #expect(kinds == ["route", "operator"] + (canceled ? [] : ["tool_call", "approval"]))
  }

  /// A call's line comes before the answer at its card, once, with the arguments the model gave rather than those
  /// the call runs with, and whether or not the call then runs.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func callIsKeptBeforeItsApproval(starts: Bool) async throws {
    let state = try TemporaryDirectory()
    let store = TranscriptStore(
      stateDirectory: state.path, settings: TuiSettings(), clock: ManualClock(1_000))
    let id = UUID().uuidString
    let transcript = ConversationTranscript(
      writer: try store.writer(for: id), route: "default", resumed: false, titled: true, withdrawing: 0)
    let given = ToolCall(id: "1", name: "cancelJob", input: .object([:]))
    let resolved = ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")]))
    transcript.append(said("cancel it"))
    transcript.append(ModelMessage(role: .assistant, parts: [.toolCall(given)]))
    let approver = TranscribingApprover(approver: ApprovesOnce(), transcript: transcript)
    _ = await approver.approve(
      ApprovalRequest(
        call: resolved, definition: jobTool("cancelJob", .signedChange, RecordingHandler()).definition,
        summary: []))
    if starts { transcript.toolStarted(given) }
    // A result, so that the release keeps the call's lines.
    transcript.append(
      ModelMessage(role: .operator_, parts: [.toolResult(id: "1", content: "done", isError: false)]))
    await transcript.release()

    let lines = try String(contentsOfFile: state.file("transcripts/\(id).jsonl"), encoding: .utf8)
      .split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    #expect(
      lines.map { $0["kind"] }
        == ["route", "operator", "assistant", "tool_call", "approval", "tool_result"]
        .map { .string($0) })
    #expect(lines.first { $0["kind"] == .string("tool_call") }?["input"] == .object([:]))
  }

  /// A resumed conversation answers on the route it was last on, or on the default route, with a notice, when that
  /// route is gone; the transcript says which.
  @Test(.timeLimit(.minutes(1)), arguments: [("quick", "quick", false), ("gone", "default", true)])
  func resumedConversationKeepsItsRouteWhileThereIsOne(route: String, answering: String, noticed: Bool)
    async throws
  {
    let scene = try await CommandScene()
    let id = try await kept([said("what is running?"), answered("Nothing.")], route: route, in: scene)
    let provider = model([[.textDelta("Still nothing."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--continue"])
      device.type("and now?\r")
      #expect(await device.waitForOutput(containing: "⏺ Still nothing.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(provider.requests.first?.route.name == answering)
    #expect(
      device.output.contains(
        "! no route is named gone now; answering with default\n") == noticed)
    #expect(try store(of: scene).load(id).routes == [route, answering])
  }

  /// A kept title is text from a model, or from a file: it is made safe before the list shows it, as before it is
  /// kept.
  @Test(.timeLimit(.minutes(1))) func titlesAreMadeSafeToShow() {
    #expect(ConversationKeeper.shown(title: "Jobs\u{1B}[2J\u{9B}31m\n\u{202E}") == "\"Jobs?[2J?31m ?\"")
    // A title from the file is held to what one written here can be: one line of at most 60 characters.
    let long = String(repeating: "a", count: 59) + "bc"
    #expect(ConversationKeeper.shown(title: long) == "\"" + String(repeating: "a", count: 59) + "b\"")
    #expect(ConversationKeeper.shown(title: " \n ") == "a conversation with no title")
    #expect(ConversationKeeper.shown(title: nil) == "a conversation with no title")
    #expect(ConversationTitle.shown(" Jobs\u{1B}]0;x\u{07}\n  failed ") == "Jobs?]0;x? failed")
  }

  /// A new conversation's transcript starts with the route its first message is answered on, and keeps each switch
  /// after that.
  @Test(.timeLimit(.minutes(1))) func routeSwitchesAreKept() async throws {
    let scene = try await CommandScene()
    let provider = model([[.textDelta("One."), .stop(.endTurn)], [.textDelta("Two."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(provider: provider, device: device, at: coordinator)
      device.type("/model quick\r")
      device.type("first\r")
      #expect(await device.waitForOutput(containing: "⏺ One.\n"))
      device.type("/model default\r")
      device.type("second\r")
      #expect(await device.waitForOutput(containing: "⏺ Two.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(provider.requests.map(\.route.name) == ["quick", "default"])
    let id = try #require(try store(of: scene).list(limit: 1).first?.id)
    #expect(try store(of: scene).load(id).routes == ["quick", "default"])
    #expect(try kinds(of: id, in: scene).prefix(2) == ["route", "operator"])
  }

  /// Startup deletes the transcripts not written to for longer than the retention period, and no other.
  @Test(.timeLimit(.minutes(1))) func startupPrunesOldTranscripts() async throws {
    let scene = try await CommandScene()
    let day: TimeInterval = 86_400
    let old = try await kept([said("long ago?"), answered("Yes.")], age: 31 * day, in: scene)
    let recent = try await kept([said("lately?"), answered("Yes.")], age: 29 * day, in: scene)
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(provider: model([]), device: device, at: coordinator)
      #expect(await tui.quit() == .done)
    }

    #expect(!FileManager.default.fileExists(atPath: transcriptPath(old, in: scene)))
    // A run with nothing said leaves no transcript of its own.
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: scene.state.file(TranscriptStore.directoryName))
        == ["\(recent).jsonl"])
  }

  /// A transcripts directory that is not this user's alone is refused: the conversation goes on, kept nowhere, and
  /// the operator is told why.
  @Test(.timeLimit(.minutes(1))) func unsafeTranscriptsDirectoryKeepsNothing() async throws {
    let scene = try await CommandScene()
    let elsewhere = try TemporaryDirectory()
    try #require(symlink(elsewhere.path, scene.state.file(TranscriptStore.directoryName)) == 0)
    let provider = model([[.textDelta("Nothing runs."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--resume"])
      #expect(
        await device.waitForOutput(
          containing: "! this conversation is not kept: transcripts is a symbolic link\n"))
      #expect(
        await device.waitForOutput(
          containing: "! no conversation can be listed: transcripts is a symbolic link\n"))
      device.type("what runs?\r")
      #expect(await device.waitForOutput(containing: "⏺ Nothing runs.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
  }

  /// A transcript another tui holds is not resumed, so that two never add to one.
  @Test(.timeLimit(.minutes(1))) func transcriptInUseIsNotResumed() async throws {
    let scene = try await CommandScene()
    let id = try await kept([said("what is running?"), answered("Nothing.")], in: scene)
    let holder = try store(of: scene).writer(for: id)
    let provider = model([[.textDelta("A new start."), .stop(.endTurn)]])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--continue"])
      #expect(
        await device.waitForOutput(
          containing: "! not resumed: it is open in another cerebryte tui; this is a new conversation\n"))
      device.type("hello\r")
      #expect(await device.waitForOutput(containing: "⏺ A new start.\n"))
      #expect(await tui.quit() == .done)
    }

    #expect(provider.requests.map(\.messages) == [[said("hello")]])
    await holder.release()
    #expect(try store(of: scene).load(id).history == [said("what is running?"), answered("Nothing.")])
  }

  /// `/resume` is refused while a turn runs, as `/clear` is, and says transcripts are off when they are.
  @Test(.timeLimit(.minutes(1))) func resumeIsRefusedMidTurn() async throws {
    let directory = try JournalDirectory()
    let maker = ConversationMaker(
      system: "system", tools: [], router: try Router(config: .defaults, providers: ["anthropic": model([])]),
      approver: TerminalApprover(inbox: TuiInbox(), signer: testSigner),
      journal: try AuditJournal(path: directory.journalPath),
      metrics: AgentMetrics(registry: MetricRegistry(role: .client, nodeID: nil, startedAt: 0)),
      logger: Logger(label: "test"))
    let store = TranscriptStore(
      stateDirectory: directory.path, settings: TuiSettings(), clock: ManualClock(1_000))
    let commands = { (keeper: ConversationKeeper?) throws in
      SlashCommands(
        conversation: try maker.make(), maker: maker, rulesPath: directory.path + "/rules.json",
        loadedRules: [],
        loadedContents: nil, credentials: CredentialChain([]), keeper: keeper)
    }
    let keeping = try commands(ConversationKeeper(store: store, maker: maker))
    let off = try commands(nil)

    for line in ["resume", "resume 1"] {
      guard case .notices(let refused) = await keeping.run(line, turnRunning: true) else {
        Issue.record("/\(line) ran mid-turn")
        continue
      }
      #expect(
        refused == ["a turn is running; wait for its answer, or press Esc to interrupt it, then /resume"])
      guard case .notices(let lines) = await off.run(line, turnRunning: false) else {
        Issue.record("/\(line) ran with transcripts off")
        continue
      }
      #expect(lines == ["transcripts are off in tui-settings.json, so no conversation is kept to resume"])
    }
  }

  /// With transcripts off, nothing is kept, and `--continue` and `--resume` are usage errors before the terminal
  /// is taken.
  @Test(.timeLimit(.minutes(1))) func transcriptsOffKeepNothing() async throws {
    let scene = try await CommandScene()
    let settings = scene.state.file(TuiSettings.fileName)
    try #require(
      FileManager.default.createFile(atPath: settings, contents: Data(#"{"transcripts":"off"}"#.utf8)))
    try #require(chmod(settings, 0o600) == 0)

    for flag in ["--continue", "--resume"] {
      let (failure, taken) = try await refusal([flag], in: scene)
      #expect(failure.status == .usage)
      #expect(
        failure.message(coordinator: "")
          == "transcripts are off in tui-settings.json, so no conversation is kept to resume")
      #expect(!taken)
    }

    let provider = model([[.textDelta("Nothing runs."), .stop(.endTurn)]])
    let titles = model([])
    let device = ScriptedTerminal(columns: 200)
    try await serving(scene) { coordinator in
      let tui = try await scene.tuiApp(provider: provider, device: device, at: coordinator, titles: titles)
      device.type("what runs?\r")
      #expect(await device.waitForOutput(containing: "⏺ Nothing runs.\n"))
      device.type("/resume\r")
      #expect(
        await device.waitForOutput(
          containing: "! transcripts are off in tui-settings.json, so no conversation is kept to resume\n"))
      #expect(await tui.quit() == .done)
    }
    #expect(!FileManager.default.fileExists(atPath: scene.state.file(TranscriptStore.directoryName)))
    #expect(titles.requests.isEmpty)
  }

  /// A resumed conversation keeps each call that starts and each answer at a card, as a new one does.
  @Test(.timeLimit(.minutes(1))) func resumedConversationKeepsCallsAndApprovals() async throws {
    let scene = try await CommandScene()
    let id = try await kept([said("what is running?"), answered("One job.")], in: scene)
    try await serving(scene) { coordinator in
      let job = try await submitted(scene, at: coordinator)
      let provider = model([
        [call("1", "listJobs"), call("2", "cancelJob", ["job_id": .string(job)]), .stop(.toolUse)],
        [.textDelta("Canceled."), .stop(.endTurn)],
      ])
      let device = ScriptedTerminal(columns: 200)
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, arguments: ["--continue"])
      device.type("cancel it\r")
      try #require(await tui.waitForCard("cancelJob"))
      device.type("y")
      #expect(await device.waitForOutput(containing: "⏺ Canceled.\n"))
      #expect(await tui.quit() == .done)
    }

    let added = try lines(of: id, in: scene).dropFirst(2)
    // The call that asks for no approval is kept as the app reads that it started, which can be after the other's.
    let calls = added.filter { $0["kind"] == .string("tool_call") }.sorted {
      $0["id"] == .string("1") && $1["id"] != .string("1")
    }
    #expect(calls.map { $0["name"] } == [.string("listJobs"), .string("cancelJob")])
    #expect(calls.map { $0["id"] } == [.string("1"), .string("2")])
    let order = added.filter { $0["id"] == .string("2") }.map { $0["kind"] }
    #expect(order == [.string("tool_call"), .string("approval")])
    let approvals = added.filter { $0["kind"] == .string("approval") }
    #expect(approvals.map { $0["id"] } == [.string("2")])
    #expect(approvals.map { $0["name"] } == [.string("cancelJob")])
    #expect(approvals.map { $0["decision"] } == [.string("once")])
    #expect(try kinds(of: id, in: scene).prefix(3) == ["operator", "assistant", "route"])
  }

  /// The leak check of `nothingSecretLeavesTheMac` over a session resumed from its transcript: the requests the
  /// resumed conversation sends, the earlier history among them, its title request, and its transcript.
  @Test(.timeLimit(.minutes(1))) func nothingSecretLeavesAResumedSession() async throws {
    let session = try await LeakySession.run()
    let scene = session.scene
    let recorded = RecordedRequests()
    let apiKey = "sk-test-\(UUID().uuidString)"
    let titles = model([])
    let ran = Mutex<(requests: [ModelRequest], credential: Credential)?>(nil)
    try await serving(scene, making: .nothing, recording: recorded) { coordinator in
      let job = try await submitted(scene, at: coordinator)
      let provider = model([
        [call("9", "listNodes"), call("10", "getJob", ["job_id": .string(job)]), .stop(.toolUse)],
        [call("11", "cancelJob", ["job_id": .string(job)]), .stop(.toolUse)],
        [.textDelta("Done again."), .stop(.endTurn)],
      ])
      let device = ScriptedTerminal(columns: 200)
      let tui = try await scene.tuiApp(
        provider: provider, device: device, at: coordinator, apiKey: apiKey, arguments: ["--continue"],
        titles: titles)
      #expect(await device.waitForOutput(containing: "! resumed \"Looking around\""))
      device.type("and once more\r")
      try #require(await tui.waitForCard("cancelJob"))
      device.type("y")
      #expect(await device.waitForOutput(containing: "⏺ Done again.\n"))
      let credential = try await tui.credentials.credential(for: "anthropic")
      #expect(await tui.quit() == .done)
      ran.withLock { $0 = (provider.requests + titles.requests, credential) }
    }
    let resumed = try #require(ran.withLock { $0 })
    #expect(resumed.requests.count == 3)
    #expect(try #require(resumed.requests.first).messages.count > session.requests[5].messages.count)

    let sent = try resumed.requests.map { try AnthropicRequest.make($0, credential: resumed.credential) }
    let haystacks =
      sent.enumerated().map {
        ("resumed request \($0.offset)", String(decoding: $0.element.body, as: UTF8.self))
      }
      + (try session.transcripts)
    session.expectNothingSecret(in: haystacks)
    try LeakNeedles(scene: scene, recorded: recorded).expectNone(in: haystacks)
    for (place, haystack) in haystacks {
      #expect(!haystack.contains(apiKey), "the credential is in the \(place)")
    }
  }
}
