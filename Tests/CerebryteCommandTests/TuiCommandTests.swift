import CerebryteAgent
import CerebryteTerminal
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import cerebryte

extension Tag {
  /// Calls a real model provider. Opt in with `CEREBRYTE_LIVE_MODEL_TESTS=1`; never run in CI.
  @Tag static var live: Self
}

/// Answers every request with one streamed reply of text, and keeps the requests sent.
private final class CannedTransport: ModelTransport {
  private let sent = Mutex<[HTTPRequestParts]>([])

  var requests: [HTTPRequestParts] { sent.withLock { $0 } }

  func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse {
    sent.withLock { $0.append(request) }
    let lines = Self.reply.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    return HTTPStreamResponse(
      status: 200, headers: [:],
      lines: AsyncThrowingStream { continuation in
        for line in lines { continuation.yield(line) }
        continuation.finish()
      })
  }

  private static let reply = #"""
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_1","role":"assistant","content":[],"usage":{"input_tokens":25,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"All quiet."}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":5}}

    event: message_stop
    data: {"type":"message_stop"}

    """#
}

/// Counts the times the command took the terminal over.
private final class Opens: Sendable {
  private let count = Mutex(0)

  var taken: Int { count.withLock { $0 } }

  func open(_ device: any TerminalDevice) -> @Sendable () throws(TerminalError) -> any TerminalDevice {
    { [self] () throws(TerminalError) in
      count.withLock { $0 += 1 }
      return device
    }
  }
}

/// `cerebryte tui` with `arguments`, on the scene's state directory unless they name one, on `device`, run while
/// `operate` types into it.
private func runTui(
  _ scene: CommandScene, _ arguments: [String] = [],
  device: ScriptedTerminal = ScriptedTerminal(columns: 200),
  transport: (any ModelTransport)? = CannedTransport(), variables: [String: String] = [:],
  opens: Opens = Opens(),
  operate: @Sendable (ScriptedTerminal) async -> Void = { _ in }
) async -> Ran {
  let terminal = TestTerminal()
  var environment = scene.environment(terminal, variables: variables)
  environment.openTerminal = opens.open(device)
  environment.modelTransport = transport
  let full =
    arguments.contains("--state-directory") ? arguments : arguments + ["--state-directory", scene.state.path]
  let running = Task { await Cerebryte.run(["tui"] + full, in: environment) }
  await operate(device)
  let status = await running.value
  return Ran(status: status, output: terminal.output, error: terminal.error)
}

@Test(.timeLimit(.minutes(1))) func notATTYIsAUsageError() async throws {
  let scene = try await CommandScene()
  let refusal = "cerebryte: cerebryte tui needs a terminal; use the other cerebryte commands in scripts\n"

  // No terminal, as when standard input or output is a pipe.
  let none = await scene.run(["tui"], at: nil)
  let terminal = TestTerminal()
  var environment = scene.environment(terminal)
  // A terminal that is gone by the time it is taken over, after startup.
  environment.openTerminal = { () throws(TerminalError) in throw .notATerminal }
  environment.modelTransport = CannedTransport()
  let status = await Cerebryte.run(["tui", "--state-directory", scene.state.path], in: environment)

  for ran in [none, Ran(status: status, output: terminal.output, error: terminal.error)] {
    #expect(ran.status == 2)
    #expect(ran.error == refusal)
    #expect(ran.output.isEmpty)
  }
}

@Test(.timeLimit(.minutes(1))) func jsonIsRefused() async throws {
  let scene = try await CommandScene()
  let opens = Opens()

  let ran = await runTui(scene, ["--json"], opens: opens)

  #expect(ran.status == 2)
  #expect(ran.error.contains("tui takes no --json: it draws on a terminal."))
  #expect(opens.taken == 0)
}

/// What follows `tui` that is none of its subcommands or options is refused without being repeated back, as a
/// mistyped `tui credentials` is.
@Test(.timeLimit(.minutes(1))) func unknownArgumentsAreRefusedWithoutRepeatingThem() async throws {
  let scene = try await CommandScene()
  for arguments in [["sk-test-value"], ["--key", "sk-test-value"], ["credentails", "sk-test-value"]] {
    let opens = Opens()

    let ran = await runTui(scene, arguments, opens: opens)

    #expect(ran.status == 2)
    #expect(!ran.output.contains("sk-test-value") && !ran.error.contains("sk-test-value"))
    #expect(opens.taken == 0)
  }
}

/// Startup reads the identity as whoami does, and fails as it would when there is none, before it takes the
/// terminal over.
@Test(.timeLimit(.minutes(1))) func noEnrollmentExitsAsTheCLIDoes() async throws {
  let scene = try await CommandScene()
  let empty = try TemporaryDirectory()
  let device = ScriptedTerminal()
  let opens = Opens()

  let ran = await runTui(scene, ["--state-directory", empty.path], device: device, opens: opens)
  let whoami = await scene.run(["whoami", "--state-directory", empty.path], at: nil)

  #expect(ran.status == 4)
  #expect(ran.status == whoami.status)
  #expect(ran.error == whoami.error)
  #expect(ran.error.hasPrefix("cerebryte: not_enrolled: "))
  #expect(device.writes.isEmpty)
  #expect(opens.taken == 0)
}

/// The whole command: the identity in the system prompt, the credential chain, a reply on the screen, a slash
/// command, and quitting.
@Test(.timeLimit(.minutes(1))) func tuiAnswersThroughTheCredentialChainAndQuits() async throws {
  let scene = try await CommandScene()
  let key = "sk-fake-\(UUID().uuidString)"
  let transport = CannedTransport()

  let ran = await runTui(scene, transport: transport, variables: ["ANTHROPIC_API_KEY": key]) { device in
    device.type("how is the fleet?\r")
    #expect(await device.waitForOutput(containing: "⏺ All quiet.\n"))
    device.type("/stats\r")
    #expect(await device.waitForOutput(containing: "! credential: environment\n"))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  let request = try #require(transport.requests.first)
  #expect(request.headers["authorization"] == "Bearer \(key)")
  let body = String(decoding: request.body, as: UTF8.self)
  #expect(body.contains("The operator's enrolled identity is device \(CommandScene.client), of kind"))
}

/// A rules file the conversation would refuse as a whole is not in force at all, and the operator is told why; the
/// app starts all the same.
@Test(.timeLimit(.minutes(1))) func rulesFileTheConversationRefusesIsNotInForce() async throws {
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let rules =
    #"{"rules":[{"effect":"deny","tool":"cancelJob"},{"effect":"allow","tool":"submitDiagnostic"}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o600]))

  let ran = await runTui(scene) { device in
    #expect(
      await device.waitForOutput(
        containing:
          "! tui-permissions.json is not in force, so no rule of it is: it allows submitDiagnostic, which "
          + "can require your presence and so always asks; /permissions changes it\n"))
    device.type("/permissions\r")
    let notInForce =
      "(tui-permissions.json, not in force: it allows submitDiagnostic, which can require your "
      + "presence and so always asks)\n"
    #expect(await device.waitForOutput(containing: "! 9  deny cancelJob  \(notInForce)"))
    #expect(await device.waitForOutput(containing: "! 10  allow submitDiagnostic  \(notInForce)"))

    // An edit that leaves the refused rule is refused, and the file is left as it was.
    device.type("/permissions deny getJob\r")
    #expect(
      await device.waitForOutput(
        containing:
          "! tui-permissions.json was not changed: it allows submitDiagnostic, which can require your "
          + "presence and so always asks; remove that rule first\n"))
    #expect(FileManager.default.contents(atPath: path) == Data(rules.utf8))

    // Removing it saves the rest, the deny among them, and puts them in force.
    device.type("/permissions remove 10\r")
    #expect(
      await device.waitForOutput(containing: "! removed from tui-permissions.json: allow submitDiagnostic\n"))
    device.type("/permissions\r")
    #expect(await device.waitForOutput(containing: "! 9  deny cancelJob  (tui-permissions.json)\n"))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  #expect(!ran.error.contains("tui-permissions.json"))
  #expect(
    try RulesFile.load(at: path) == [
      PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .file)
    ])
}

/// A rules file with a rule that matches an argument the tool does not have, or a value it can never take, is not
/// in force, and says why; removing the rule puts the rest in force.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      #"{"jobid":"\#(String(repeating: "c", count: 64))"}"#,
      "it matches jobid, which cancelJob does not take"
    ),
    (
      #"{"band":"Interactive"}"#,
      "it matches band on \"Interactive\", which no call can give it: band must be one of: interactive, ci, "
        + "batch, background"
    ),
  ])
func rulesFileMatchingAnArgumentTheToolCannotBeGivenIsNotInForce(match: String, problem: String) async throws
{
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let tool = match.contains("band") ? "submitDiagnostic" : "cancelJob"
  let rules =
    #"{"rules":[{"effect":"deny","tool":"getJob"},{"effect":"deny","tool":"\#(tool)","match":\#(match)}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o600]))

  // Wide enough that the notice does not wrap.
  let ran = await runTui(scene, device: ScriptedTerminal(columns: 300)) { device in
    #expect(
      await device.waitForOutput(
        containing:
          "! tui-permissions.json is not in force, so no rule of it is: \(problem); /permissions changes it\n"
      ))
    device.type("/permissions remove 10\r")
    #expect(await device.waitForOutput(containing: "! removed from tui-permissions.json: deny \(tool)("))
    device.type("/permissions\r")
    #expect(await device.waitForOutput(containing: "! 9  deny getJob  (tui-permissions.json)\n"))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  #expect(
    try RulesFile.load(at: path) == [PermissionRule(effect: .deny, tool: "getJob", match: [:], source: .file)]
  )
}

/// A refused file with two rules the conversation refuses is repaired one removal at a time: each is saved, and the
/// file comes into force once neither is left.
@Test(.timeLimit(.minutes(1))) func refusedRulesFileIsRepairedOneRuleAtATime() async throws {
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let rules =
    #"{"rules":[{"effect":"deny","tool":"cancelJob"},{"effect":"deny","tool":"nosuch"},"#
    + #"{"effect":"ask","tool":"other"}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o600]))

  let ran = await runTui(scene) { device in
    #expect(
      await device.waitForOutput(containing: "! tui-permissions.json is not in force, so no rule of it is"))
    device.type("/permissions remove 10\r")
    #expect(await device.waitForOutput(containing: "! removed from tui-permissions.json: deny nosuch\n"))
    #expect(
      await device.waitForOutput(
        containing: "! tui-permissions.json is still not in force: it names other, which is no tool\n"))
    device.type("/permissions\r")
    #expect(
      await device.waitForOutput(
        containing:
          "! 9  deny cancelJob  (tui-permissions.json, not in force: it names other, which is no tool)\n"))

    device.type("/permissions remove 10\r")
    #expect(await device.waitForOutput(containing: "! removed from tui-permissions.json: ask other\n"))
    device.type("/permissions\r")
    #expect(await device.waitForOutput(containing: "! 9  deny cancelJob  (tui-permissions.json)\n"))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  #expect(
    try RulesFile.load(at: path) == [
      PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .file)
    ])
}

/// The file cannot be written while it allows a tool needing the operator's presence, so removing one such rule
/// removes them all, and says which.
@Test(.timeLimit(.minutes(1))) func removingATouchToolAllowRemovesEveryOne() async throws {
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let rules =
    #"{"rules":[{"effect":"allow","tool":"submitDiagnostic"},{"effect":"deny","tool":"cancelJob"},"#
    + #"{"effect":"allow","tool":"submitDiagnostic","match":{"band":"batch"}}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o600]))

  let ran = await runTui(scene) { device in
    #expect(
      await device.waitForOutput(containing: "! tui-permissions.json is not in force, so no rule of it is"))
    device.type("/permissions remove 9\r")
    #expect(
      await device.waitForOutput(
        containing:
          "! removed rule 9 (allow submitDiagnostic), and also rule 11 (allow submitDiagnostic(band=\"batch\")): "
          + "no rule may allow a tool that needs your presence\n"))
    device.type("/permissions\r")
    #expect(await device.waitForOutput(containing: "! 9  deny cancelJob  (tui-permissions.json)\n"))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  #expect(
    try RulesFile.load(at: path) == [
      PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .file)
    ])
}

/// Each touch-tool allow removed with the one named is named by its text as well as its number.
@Test(.timeLimit(.minutes(1))) func removingSeveralTouchToolAllowsNamesEachOne() async throws {
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let rules =
    #"{"rules":[{"effect":"deny","tool":"cancelJob"},{"effect":"allow","tool":"submitDiagnostic","#
    + #""match":{"band":"batch"}},{"effect":"allow","tool":"submitDiagnostic"},"#
    + #"{"effect":"allow","tool":"submitDiagnostic","match":{"run_seconds":0}}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o600]))

  let ran = await runTui(scene) { device in
    #expect(
      await device.waitForOutput(containing: "! tui-permissions.json is not in force, so no rule of it is"))
    device.type("/permissions remove 11\r")
    #expect(
      await device.waitForOutput(
        containing:
          "! removed rule 11 (allow submitDiagnostic), and also rules 10 (allow submitDiagnostic(band=\"batch\")), "
          + "12 (allow submitDiagnostic(run_seconds=0)): no rule may allow a tool that needs your presence\n")
    )
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  #expect(
    try RulesFile.load(at: path) == [
      PermissionRule(effect: .deny, tool: "cancelJob", match: [:], source: .file)
    ])
}

/// While the file allows a tool needing the operator's presence, that rule has to go first.
@Test(.timeLimit(.minutes(1))) func otherRulesWaitForTheTouchToolAllow() async throws {
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let rules = #"{"rules":[{"effect":"allow","tool":"submitDiagnostic"},{"effect":"deny","tool":"nosuch"}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o600]))

  let ran = await runTui(scene) { device in
    #expect(
      await device.waitForOutput(containing: "! tui-permissions.json is not in force, so no rule of it is"))
    device.type("/permissions remove 10\r")
    #expect(
      await device.waitForOutput(
        containing: "! remove rule 9 first: it allows submitDiagnostic, which needs your presence\n"))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
  #expect(FileManager.default.contents(atPath: path) == Data(rules.utf8))
}

/// A rules file that is not the operator's own is refused, as the other state files are.
@Test(.timeLimit(.minutes(1))) func rulesFileOthersCanReadIsRefused() async throws {
  let scene = try await CommandScene()
  let path = scene.state.path + "/tui-permissions.json"
  let rules = #"{"rules":[{"effect":"deny","tool":"cancelJob"}]}"#
  #expect(
    FileManager.default.createFile(
      atPath: path, contents: Data(rules.utf8), attributes: [.posixPermissions: 0o644]))
  let opens = Opens()

  let ran = await runTui(scene, opens: opens)

  #expect(ran.status == 4)
  #expect(ran.error == "cerebryte: tui_permissions_unusable: \(path): its mode is not 0600\n")
  #expect(opens.taken == 0)
}

@Test(
  .timeLimit(.minutes(1)), .tags(.live),
  .enabled(
    if: ProcessInfo.processInfo.environment["CEREBRYTE_LIVE_MODEL_TESTS"] == "1",
    "needs CEREBRYTE_LIVE_MODEL_TESTS=1 and ANTHROPIC_API_KEY"))
func liveTuiAnswers() async throws {
  let scene = try await CommandScene()
  let variables = ProcessInfo.processInfo.environment.filter { $0.key == "ANTHROPIC_API_KEY" }

  let ran = await runTui(scene, transport: URLSessionModelTransport(), variables: variables) { device in
    device.type("Reply with the one word ready, and call no tool.\r")
    #expect(await device.waitForOutput(containing: "⏺ "))
    device.type("/quit\r")
  }

  #expect(ran.status == 0, "\(ran.error)")
}
