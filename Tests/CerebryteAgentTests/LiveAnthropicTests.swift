#if os(macOS)
  import CerebryteAgent
  import Foundation
  import Testing

  extension Tag {
    /// Calls the real Anthropic API with `ANTHROPIC_API_KEY`. Opt in with `CEREBRYTE_LIVE_MODEL_TESTS=1`;
    /// never run in CI.
    @Tag static var live: Self
  }

  private var liveTestsEnabled: Bool {
    ProcessInfo.processInfo.environment["CEREBRYTE_LIVE_MODEL_TESTS"] == "1"
  }

  @Test(
    .timeLimit(.minutes(1)), .tags(.live),
    .enabled(if: liveTestsEnabled, "needs CEREBRYTE_LIVE_MODEL_TESTS=1 and ANTHROPIC_API_KEY"))
  func liveSmoke() async throws {
    let provider = AnthropicProvider(
      credentials: CredentialChain([
        EnvironmentCredentialSource(variables: ProcessInfo.processInfo.environment)
      ]),
      transport: URLSessionModelTransport())
    var router = try Router(config: .defaults, providers: ["anthropic": provider])
    try router.switchConversationRoute(to: "quick")
    let echo = CountingHandler(.result(.object(["echoed": .bool(true)]), untrusted: []))
    let number = Parameter(
      name: "number", kind: .integer(min: 0, max: 100), required: true, description: "The number to echo.")
    let echoNumber = Tool(
      definition: ToolDefinition(
        name: "echoNumber", description: "Echoes a number back.", parameters: [number], effect: .read,
        touchPossible: false),
      handler: echo)
    let conversation = try Conversation(
      system: "You are a test of a tool-using client. Do what the user asks.", tools: [echoNumber],
      router: router, permissions: PermissionEngine(rules: []), approver: RecordingApprover(.decline))

    let events = await events(of: conversation.send("call echoNumber with 7, then say done"))

    #expect(echo.inputs == [.object(["number": .integer(7)])])
    #expect(events.last == .turnEnded(.completed))
  }
#endif
