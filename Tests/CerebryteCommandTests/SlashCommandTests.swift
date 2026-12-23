import CerebryteAgent
import CerebryteMetrics
import Foundation
import Logging
import Testing

@testable import cerebryte

/// Tools named as the tui's are: a read, a change, and a change that can require the operator's presence, with
/// the band and exit code a submission takes.
private func slashTools() -> [Tool] {
  let submit = ToolDefinition(
    name: "submitDiagnostic", description: "",
    parameters: [
      Parameter(
        name: "band", kind: .enumeration(["interactive", "ci", "batch", "background"]),
        required: false, description: ""),
      Parameter(name: "exit_code", kind: .integer(min: 0, max: 255), required: false, description: ""),
    ],
    effect: .signedChange, touchPossible: true)
  return [
    jobTool("getJob", .read, RecordingHandler()), jobTool("cancelJob", .signedChange, RecordingHandler()),
    Tool(definition: submit, handler: RecordingHandler()),
  ]
}

private let builtInRuleCount = 8

/// The app's loop over the tui's own slash commands, with a journal and a rules file in a directory of the test's
/// own. Wide enough that no notice wraps.
private struct Slash {
  let directory: JournalDirectory
  var harness: LoopHarness
  let commands: SlashCommands

  init(
    provider: any ModelProvider = ScriptedProvider(turns: []),
    credentials: CredentialChain = CredentialChain([]),
    saveRules: @escaping SlashCommands.SaveRules = SlashCommands.writeRules
  )
    throws
  {
    let directory = try JournalDirectory()
    let journal = try AuditJournal(path: directory.journalPath)
    let metrics = AgentMetrics(registry: MetricRegistry(role: .client, nodeID: nil, startedAt: 0))
    let config = RoutingConfig(
      routes: [
        "default": Route(name: "default", provider: "p", model: "big", effort: "medium", fallback: "quick"),
        "quick": Route(name: "quick", provider: "p", model: "small", effort: "low"),
      ], use: ["conversation": "default"])
    let router = try Router(config: config, providers: ["p": provider])
    let rulesPath = directory.path + "/" + SlashCommands.rulesFileName
    var made: SlashCommands?
    harness = try LoopHarness(
      device: ScriptedTerminal(columns: 200),
      making: { approver in
        let maker = ConversationMaker(
          system: "system", tools: slashTools(), router: router, approver: approver, journal: journal,
          metrics: metrics, logger: Logger(label: "test"))
        let conversation = try maker.make()
        let commands = SlashCommands(
          conversation: conversation, maker: maker, rulesPath: rulesPath, loadedRules: [],
          loadedContents: nil,
          credentials: credentials, saveRules: saveRules)
        made = commands
        return (conversation, commands)
      })
    self.directory = directory
    commands = try #require(made)
  }

  var rulesPath: String { directory.path + "/" + SlashCommands.rulesFileName }
  var output: String { harness.device.output }

  /// Types `line` and Enter; false once the app quits.
  mutating func enter(_ line: String) async -> Bool {
    await harness.read(line + "\r")
  }

  var rules: [PermissionRule] {
    get async { await commands.conversation.rules }
  }
}

@Test(.timeLimit(.minutes(1))) func helpListsEveryCommand() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/help"))
  for line in SlashCommands.help { #expect(slash.output.contains("! \(line)\n")) }
  for command in ["/help", "/permissions", "/model", "/stats", "/clear", "/quit"] {
    #expect(SlashCommands.help.contains { $0.hasPrefix(command + ":") })
  }
  #expect(
    slash.output.contains("/clear: start a new conversation; session rules and a /model choice do not carry"))

  #expect(await slash.enter("/help me"))
  #expect(slash.output.contains("! usage: /help\n"))
}

@Test(.timeLimit(.minutes(1))) func permissionsListsEveryRuleWithItsSource() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/permissions deny submitDiagnostic(band=interactive)"))
  #expect(await slash.enter("/permissions ask getJob --session"))
  #expect(await slash.enter("/permissions"))

  #expect(slash.output.contains("! 1  allow fleetHealth  (built-in)\n"))
  #expect(slash.output.contains("! 8  ask cancelJob  (built-in)\n"))
  #expect(slash.output.contains("! 9  deny submitDiagnostic(band=\"interactive\")  (tui-permissions.json)\n"))
  #expect(slash.output.contains("! 10  ask getJob  (session)\n"))
}

@Test(.timeLimit(.minutes(1))) func permissionsAddWritesTheFileWithMode0600() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/permissions deny submitDiagnostic(band=interactive, exit_code=1)"))

  #expect(
    slash.output.contains(
      "! added to tui-permissions.json: deny submitDiagnostic(band=\"interactive\",exit_code=1)\n"))
  let mode = try FileManager.default.attributesOfItem(atPath: slash.rulesPath)[.posixPermissions] as? Int
  #expect(mode == 0o600)
  let expected = PermissionRule(
    effect: .deny, tool: "submitDiagnostic",
    match: ["band": .string("interactive"), "exit_code": .integer(1)],
    source: .file)
  #expect(try RulesFile.load(at: slash.rulesPath) == [expected])
  #expect(await slash.rules.filter { $0.source == .file } == [expected])

  // Removing it writes the file again, without it.
  #expect(await slash.enter("/permissions remove \(builtInRuleCount + 1)"))
  #expect(slash.output.contains("! removed from tui-permissions.json: deny submitDiagnostic("))
  #expect(try RulesFile.load(at: slash.rulesPath).isEmpty)
  #expect(await slash.rules.count == builtInRuleCount)
}

@Test(.timeLimit(.minutes(1))) func unknownToolRuleIsRefused() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  for line in ["/permissions allow nosuch", "/permissions deny nosuch(band=batch) --session"] {
    #expect(await slash.enter(line))
  }

  let refusal = "! no tool is named nosuch; the tools are: getJob, cancelJob, submitDiagnostic\n"
  #expect(slash.output.components(separatedBy: refusal).count == 3)
  #expect(!FileManager.default.fileExists(atPath: slash.rulesPath))
  #expect(await slash.rules.count == builtInRuleCount)
}

/// A rule that matches an argument the tool does not have, or a value it can never take, is refused, in the file
/// and the session alike.
@Test(.timeLimit(.minutes(1))) func ruleOnAnArgumentTheToolCannotBeGivenIsRefused() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())
  let id = String(repeating: "c", count: 64)

  for suffix in ["", " --session"] {
    #expect(await slash.enter("/permissions deny cancelJob(jobid=\(id))\(suffix)"))
    #expect(await slash.enter("/permissions deny submitDiagnostic(band=Interactive)\(suffix)"))
  }

  let unknown = "! cancelJob takes no argument named jobid; its arguments are: job_id\n"
  let unfit =
    "! no call to submitDiagnostic can match band=\"Interactive\": band must be one of: interactive, ci, "
    + "batch, background\n"
  #expect(slash.output.components(separatedBy: unknown).count == 3)
  #expect(slash.output.components(separatedBy: unfit).count == 3)
  #expect(!FileManager.default.fileExists(atPath: slash.rulesPath))
  #expect(await slash.rules.count == builtInRuleCount)
}

/// No rule, in the file or the session, may allow a tool that can require the operator's presence.
@Test(.timeLimit(.minutes(1))) func ruleAllowingATouchToolIsRefused() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  for line in [
    "/permissions allow submitDiagnostic", "/permissions allow submitDiagnostic(band=batch) --session",
  ] {
    #expect(await slash.enter(line))
  }

  let refusal = "! submitDiagnostic can require your presence, so no rule may allow it; it always asks\n"
  #expect(slash.output.components(separatedBy: refusal).count == 3)
  #expect(!FileManager.default.fileExists(atPath: slash.rulesPath))
  #expect(await slash.rules.count == builtInRuleCount)
  // Asking or denying is allowed.
  #expect(await slash.enter("/permissions deny submitDiagnostic --session"))
  #expect(slash.output.contains("! added for this conversation: deny submitDiagnostic\n"))
}

@Test(.timeLimit(.minutes(1))) func permissionsRemoveRefusesBuiltInRulesAndUnknownNumbers() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())
  #expect(await slash.enter("/permissions deny cancelJob --session"))

  #expect(await slash.enter("/permissions remove 1"))
  #expect(await slash.enter("/permissions remove 99"))
  #expect(await slash.enter("/permissions remove one"))
  #expect(await slash.enter("/permissions maybe getJob"))
  #expect(await slash.enter("/permissions deny getJob(band)"))

  #expect(
    slash.output.contains(
      "! rule 1 is built in and cannot be removed; add a deny or ask rule to override it\n"))
  #expect(slash.output.contains("! no rule is numbered 99; /permissions lists them\n"))
  #expect(slash.output.components(separatedBy: "! usage: /permissions allow|ask|deny").count == 3)
  #expect(slash.output.contains("! a rule is <tool> or <tool>(name=value,…)\n"))
  #expect(await slash.rules.count == builtInRuleCount + 1)

  #expect(await slash.enter("/permissions remove \(builtInRuleCount + 1)"))
  #expect(slash.output.contains("! removed from this conversation: deny cancelJob\n"))
  #expect(await slash.rules.count == builtInRuleCount)
}

/// What this run knows the rules file to hold is what it wrote, whatever the file holds by the time the write
/// returns: a change something else made then is not written over.
@Test(.timeLimit(.minutes(1))) func changeMadeAsTheRulesAreSavedIsNotWrittenOver() async throws {
  let another = #"{"rules":[{"effect":"deny","tool":"getJob"}]}"#
  var slash = try Slash(saveRules: { rules, path, definitions throws(RulesFileError) in
    let written = try SlashCommands.writeRules(rules, path, definitions)
    // Something else replaces the file before the save returns.
    #expect(FileManager.default.createFile(atPath: path, contents: Data(another.utf8)))
    return written
  })
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/permissions deny cancelJob"))
  #expect(await slash.enter("/permissions ask getJob"))

  #expect(slash.output.contains("! added to tui-permissions.json: deny cancelJob\n"))
  #expect(slash.output.contains("! tui-permissions.json changed since it was loaded;"))
  #expect(FileManager.default.contents(atPath: slash.rulesPath) == Data(another.utf8))
}

/// Rules change while a turn runs, for its next call; only the route waits for the turn to end.
@Test(.timeLimit(.minutes(1))) func ruleEditsApplyMidTurnButARouteSwitchWaits() async throws {
  var slash = try Slash(provider: HangingProvider())
  #expect(await slash.harness.loop.start())
  #expect(await slash.enter("go"))

  #expect(await slash.enter("/permissions deny cancelJob --session"))
  #expect(await slash.enter("/permissions deny getJob"))
  #expect(await slash.enter("/model quick"))
  #expect(await slash.enter("/clear"))

  #expect(slash.output.contains("! added for this conversation: deny cancelJob\n"))
  #expect(slash.output.contains("! added to tui-permissions.json: deny getJob\n"))
  #expect(await slash.rules.filter { $0.effect == .deny }.map(\.tool) == ["getJob", "cancelJob"])
  #expect(
    slash.output.contains(
      "! a turn is running; switch the route once it ends, or press Esc to interrupt it\n"))
  #expect(await slash.commands.conversation.conversationRoute.name == "default")
  #expect(
    slash.output.contains(
      "! a turn is running; wait for its answer, or press Esc to interrupt it, then /clear\n"))
}

@Test(.timeLimit(.minutes(1))) func modelListsTheRoutesAndSwitches() async throws {
  let provider = ScriptedProvider(turns: [[.textDelta("hi"), .stop(.endTurn)]])
  var slash = try Slash(provider: provider)
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/model"))
  #expect(slash.output.contains("! * default: p big, effort medium, falls back to quick\n"))
  #expect(slash.output.contains("!   quick: p small, effort low\n"))

  #expect(await slash.enter("/model nosuch"))
  #expect(slash.output.contains("! no route is named nosuch; the routes are: default, quick\n"))
  #expect(await slash.enter("/model quick"))
  #expect(slash.output.contains("! route quick from the next request: p small, effort low\n"))

  #expect(await slash.enter("go"))
  #expect(await slash.harness.finishTurn())
  #expect(provider.requests.map(\.route.name) == ["quick"])
}

@Test(.timeLimit(.minutes(1))) func modelSwitchShowsInStats() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/stats"))
  #expect(slash.output.contains("! route: default (p big, effort medium)\n"))
  #expect(await slash.enter("/model quick"))
  #expect(await slash.enter("/stats"))
  #expect(slash.output.contains("! route: quick (p small, effort low)\n"))
}

@Test(.timeLimit(.minutes(1))) func statsNamesTheCredentialSourceNeverItsValue() async throws {
  let key = "sk-fake-\(UUID().uuidString)"
  let chain = RejectedCredentials([EnvironmentCredentialSource(variables: ["ANTHROPIC_API_KEY": key])]).chain
  let provider = ScriptedProvider(turns: [[.textDelta("hi"), .stop(.endTurn)]])
  var slash = try Slash(provider: provider, credentials: chain)
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/stats"))
  #expect(slash.output.contains("! credential: none\n"))
  #expect(slash.output.contains("! nothing counted yet\n"))

  _ = try await chain.credential(for: "anthropic")
  #expect(await slash.enter("go"))
  #expect(await slash.harness.finishTurn())
  #expect(await slash.enter("/stats"))
  #expect(slash.output.contains("! credential: environment\n"))
  #expect(slash.output.contains("! tui_turns_total{outcome=completed} 1\n"))
  #expect(!slash.output.contains(key))
}

@Test(.timeLimit(.minutes(1))) func clearStartsANewConversationWithoutSessionRules() async throws {
  let provider = ScriptedProvider(turns: [
    [.textDelta("one"), .stop(.endTurn)], [.textDelta("two"), .stop(.endTurn)],
  ])
  var slash = try Slash(provider: provider)
  #expect(await slash.harness.loop.start())
  #expect(await slash.enter("first"))
  #expect(await slash.harness.finishTurn())
  #expect(await slash.enter("/permissions deny cancelJob"))
  #expect(await slash.enter("/permissions deny getJob --session"))
  #expect(await slash.enter("/model quick"))
  let before = slash.commands.conversation.id

  #expect(await slash.enter("/clear"))

  #expect(
    slash.output.contains("! a new conversation; session rules and a /model choice were not carried over\n"))
  #expect(slash.commands.conversation.id != before)
  let kept = await slash.rules.filter { $0.source != .builtin }
  #expect(kept == [PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .file)])
  #expect(await slash.commands.conversation.conversationRoute.name == "default")

  // The app sends to the new conversation, whose history starts empty.
  #expect(await slash.enter("second"))
  #expect(await slash.harness.finishTurn())
  #expect(provider.requests.last?.messages == [ModelMessage(role: .operator_, parts: [.text("second")])])
  #expect(await slash.commands.conversation.history.count == 2)
}

@Test(.timeLimit(.minutes(1))) func quitEndsTheApp() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/quit now"))
  #expect(slash.output.contains("! usage: /quit\n"))
  #expect(await slash.enter("/quit") == false)
}

/// A slash command is only what the operator types: the model's text that reads like one is shown, never run.
@Test(.timeLimit(.minutes(1))) func modelTextStartingWithSlashIsNotACommand() async throws {
  let text = "/permissions allow cancelJob\n/clear\n/quit\n"
  let provider = ScriptedProvider(turns: [[.textDelta(text), .stop(.endTurn)]])
  var slash = try Slash(provider: provider)
  #expect(await slash.harness.loop.start())
  let conversation = slash.commands.conversation.id

  #expect(await slash.enter("go"))
  #expect(await slash.harness.finishTurn())

  #expect(slash.output.contains("⏺ /permissions allow cancelJob\n  /clear\n  /quit\n"))
  #expect(!slash.output.contains("added to"))
  #expect(!FileManager.default.fileExists(atPath: slash.rulesPath))
  #expect(await slash.rules.count == builtInRuleCount)
  #expect(slash.commands.conversation.id == conversation)
  // Still running.
  #expect(await slash.enter("/help"))
}

/// A value keeps the spaces typed inside it.
@Test(.timeLimit(.minutes(1))) func ruleValuesKeepTheirSpaces() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/permissions deny getJob(job_id=tidy  up)  --session"))

  let added = PermissionRule(
    effect: .deny, tool: "getJob", match: ["job_id": .string("tidy  up")], source: .session)
  #expect(await slash.rules.last == added)
}

/// An edit never writes over a rules file that something else changed since it was loaded or last saved.
@Test(.timeLimit(.minutes(1))) func editRefusesAFileChangedElsewhere() async throws {
  let refusal =
    "! tui-permissions.json changed since it was loaded; restart cerebryte tui to pick up the change\n"

  // Made where there was none at load.
  var slash = try Slash()
  #expect(await slash.harness.loop.start())
  let other = Data(#"{"rules":[{"effect":"deny","tool":"cancelJob"}]}"#.utf8)
  #expect(FileManager.default.createFile(atPath: slash.rulesPath, contents: other))
  #expect(await slash.enter("/permissions deny getJob"))
  #expect(slash.output.contains(refusal))
  #expect(FileManager.default.contents(atPath: slash.rulesPath) == other)
  #expect(await slash.rules.count == builtInRuleCount)

  // Changed after this run's own save.
  var saving = try Slash()
  #expect(await saving.harness.loop.start())
  #expect(await saving.enter("/permissions deny getJob"))
  let edited = Data(#"{"rules":[]}"#.utf8)
  #expect(FileManager.default.contents(atPath: saving.rulesPath) != edited)
  try edited.write(to: URL(fileURLWithPath: saving.rulesPath))
  #expect(await saving.enter("/permissions deny cancelJob"))
  #expect(saving.output.contains(refusal))
  #expect(FileManager.default.contents(atPath: saving.rulesPath) == edited)
  #expect(await saving.rules.filter { $0.source == .file }.map(\.tool) == ["getJob"])
}

/// A rule number is whatever the operator typed: one out of range, at the edge of `Int` or past it, is refused,
/// and nothing is written.
@Test(.timeLimit(.minutes(1))) func removeRefusesNumbersOutOfRange() async throws {
  var slash = try Slash()
  #expect(await slash.harness.loop.start())

  #expect(await slash.enter("/permissions remove -9223372036854775808"))
  #expect(await slash.enter("/permissions remove 0"))
  #expect(await slash.enter("/permissions remove 99999999999999999999"))

  #expect(slash.output.contains("! no rule is numbered -9223372036854775808; /permissions lists them\n"))
  #expect(slash.output.contains("! no rule is numbered 0; /permissions lists them\n"))
  #expect(slash.output.contains("! usage: /permissions allow|ask|deny"))
  #expect(!FileManager.default.fileExists(atPath: slash.rulesPath))
  #expect(await slash.rules.count == builtInRuleCount)
}

/// A rule may follow its effect on the next line.
@Test(.timeLimit(.minutes(1))) func ruleMayFollowItsEffectOnANewLine() async throws {
  let slash = try Slash()

  _ = await slash.commands.run("permissions deny\ngetJob --session", turnRunning: false)

  #expect(
    await slash.rules.last == PermissionRule(effect: .deny, tool: "getJob", match: [:], source: .session))
}
