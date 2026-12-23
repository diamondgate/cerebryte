import CerebryteAgent
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteTerminal
@testable import cerebryte

/// A terminal a test types into and reads back, with no TTY behind it. It stamps each read as it is typed, as a
/// device stamps one as it reads it. It counts the reads its reader asks for, and can hold a write open, so that a
/// test can type while the app is writing.
final class ScriptedTerminal: TerminalDevice {
  private struct Input {
    /// Each read typed and not yet taken, with its stamp; nil when typed before the reader gave its clock.
    var queued: [(bytes: [UInt8], time: Duration?)] = []
    var waiting: CheckedContinuation<TerminalRead?, Never>?
    var now: (@Sendable () -> Duration)?
    var asked = 0
    var cancelled = false
    var ended = false
  }

  private struct Output {
    var columns: Int
    var rows: Int
    var writes: [String] = []
    var holdText: String?
    var holding = false
  }

  let colorAllowed: Bool
  private let input = Mutex(Input())
  private let state: Mutex<Output>
  private let held = DispatchSemaphore(value: 0)
  private let resize = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

  init(columns: Int = 80, rows: Int = 24, colorAllowed: Bool = false) {
    self.colorAllowed = colorAllowed
    state = Mutex(Output(columns: columns, rows: rows))
  }

  var writes: [String] { state.withLock { $0.writes } }
  var output: String { writes.joined() }

  /// The next write that contains `text` waits for ``releaseWrite()`` before it is recorded and returns.
  func holdWrite(containing text: String) {
    state.withLock { $0.holdText = text }
  }

  var isHoldingWrite: Bool { state.withLock { $0.holding } }

  func releaseWrite() {
    held.signal()
  }

  func write(_ text: String) throws(TerminalError) {
    let mustHold = state.withLock { state in
      guard let hold = state.holdText, text.contains(hold) else { return false }
      state.holdText = nil
      state.holding = true
      return true
    }
    if mustHold { held.wait() }
    state.withLock {
      $0.writes.append(text)
      $0.holding = false
    }
  }

  func size() -> (columns: Int, rows: Int) {
    state.withLock { ($0.columns, $0.rows) }
  }

  func bytes(stampedBy now: @escaping @Sendable () -> Duration) -> AsyncStream<TerminalRead> {
    input.withLock { $0.now = now }
    return AsyncStream(unfolding: { [self] in await nextRead() })
  }

  func resizes() -> AsyncStream<Void> { resize.stream }

  /// How many reads the reader has asked for: one more than it has taken while it waits for the next.
  var readsAsked: Int { input.withLock { $0.asked } }
  var isWaitingForRead: Bool { input.withLock { $0.waiting != nil } }

  /// Delivers `text` as one read.
  func type(_ text: String) {
    let bytes = Array(text.utf8)
    let waiting = input.withLock { input in
      let time = input.now?()
      guard let waiting = input.waiting, let time else {
        input.queued.append((bytes, time))
        return (CheckedContinuation<TerminalRead?, Never>, TerminalRead)?.none
      }
      input.waiting = nil
      return (waiting, TerminalRead(bytes: bytes, time: time))
    }
    if let (continuation, read) = waiting { continuation.resume(returning: read) }
  }

  /// Ends the input, as a terminal that closes does, once what was typed is read.
  func endInput() {
    let waiting = input.withLock { input in
      input.ended = true
      defer { input.waiting = nil }
      return input.waiting
    }
    waiting?.resume(returning: nil)
  }

  private func nextRead() async -> TerminalRead? {
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<TerminalRead?, Never>) in
        let ready = input.withLock { input -> TerminalRead?? in
          input.asked += 1
          if input.cancelled { return .some(nil) }
          if !input.queued.isEmpty {
            let typed = input.queued.removeFirst()
            return .some(TerminalRead(bytes: typed.bytes, time: typed.time ?? input.now?() ?? .zero))
          }
          if input.ended { return .some(nil) }
          input.waiting = continuation
          return .none
        }
        if let ready { continuation.resume(returning: ready) }
      }
    } onCancel: {
      let waiting = input.withLock { input in
        input.cancelled = true
        defer { input.waiting = nil }
        return input.waiting
      }
      waiting?.resume(returning: nil)
    }
  }

  func resize(columns: Int, rows: Int) {
    state.withLock {
      $0.columns = columns
      $0.rows = rows
    }
    resize.continuation.yield()
  }

  /// Waits, a bounded time, for the output to contain `text`.
  func waitForOutput(containing text: String) async -> Bool {
    await eventually { output.contains(text) }
  }
}

/// Waits, a bounded time, for `condition`.
func eventually(_ condition: () -> Bool) async -> Bool {
  for _ in 0..<4000 {
    if condition() { return true }
    try? await Task.sleep(for: .milliseconds(5))
  }
  return false
}

/// The signer every test card names.
let testSigner = OperatorIdentity(kind: "operator", deviceID: "device-1")

/// A clock that moves only when the test moves it. A sleep ends once the clock reaches its deadline, or throws if
/// its task is cancelled first.
final class HandClock: Clock, Sendable {
  struct Instant: InstantProtocol {
    var offset: Duration

    func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    func duration(to other: Instant) -> Duration { other.offset - offset }
    static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  private struct Sleeper {
    var deadline: Duration
    var continuation: CheckedContinuation<Void, any Error>
  }

  private struct State {
    var now = Duration.zero
    var sleepers: [Int: Sleeper] = [:]
    var cancelled: Set<Int> = []
    var nextID = 0
  }

  private let state = Mutex(State())

  var now: Instant { Instant(offset: state.withLock { $0.now }) }
  var minimumResolution: Duration { .zero }

  /// When each sleep waiting now ends.
  var deadlines: [Duration] { state.withLock { $0.sleepers.values.map(\.deadline) } }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    let id = state.withLock { state in
      defer { state.nextID += 1 }
      return state.nextID
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let outcome: Result<Void, any Error>? = state.withLock { state in
          if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
          if deadline.offset <= state.now { return .success(()) }
          state.sleepers[id] = Sleeper(deadline: deadline.offset, continuation: continuation)
          return nil
        }
        if let outcome { continuation.resume(with: outcome) }
      }
    } onCancel: {
      let sleeper = state.withLock { state in
        guard let sleeper = state.sleepers.removeValue(forKey: id) else {
          state.cancelled.insert(id)
          return Sleeper?.none
        }
        return sleeper
      }
      sleeper?.continuation.resume(throwing: CancellationError())
    }
  }

  func advance(by duration: Duration) {
    let due = state.withLock { state in
      state.now += duration
      let due = state.sleepers.filter { $0.value.deadline <= state.now }
      for id in due.keys { state.sleepers[id] = nil }
      return due.values.map(\.continuation)
    }
    due.forEach { $0.resume() }
  }
}

/// A provider whose response never ends until its request is cancelled.
final class HangingProvider: ModelProvider {
  let id = "hanging"
  private let open = Mutex<[AsyncThrowingStream<ModelEvent, any Error>.Continuation]>([])

  func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
    AsyncThrowingStream { continuation in
      open.withLock { $0.append(continuation) }
    }
  }
}

/// Runs and counts the calls it is given.
final class RecordingHandler: ToolHandler {
  private let recorded = Mutex<[JSONValue]>([])

  var inputs: [JSONValue] { recorded.withLock { $0 } }

  func run(_ input: JSONValue) async -> ToolOutcome {
    recorded.withLock { $0.append(input) }
    return .result(.object(["ok": .bool(true)]), untrusted: [])
  }
}

/// The commands a test types after a slash: `quit`, and `echo` with what follows it.
struct TestCommands: SlashCommandTable {
  func run(_ line: String, turnRunning: Bool) async -> SlashCommandOutcome? {
    if line == "quit" { return .quit }
    guard line.hasPrefix("echo ") else { return nil }
    return .notices([String(line.dropFirst(5))])
  }
}

func jobTool(
  _ name: String, _ effect: ToolDefinition.Effect, touchPossible: Bool = false, _ handler: any ToolHandler
)
  -> Tool
{
  Tool(
    definition: ToolDefinition(
      name: name, description: name,
      parameters: [Parameter(name: "job_id", kind: .string(maxLength: 64), required: true, description: "")],
      effect: effect, touchPossible: touchPossible),
    handler: handler)
}

/// A directory for one test's journal, removed when it is released.
final class JournalDirectory: Sendable {
  let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path

  init() throws {
    try FileManager.default.createDirectory(
      atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  }

  deinit { try? FileManager.default.removeItem(atPath: path) }

  var journalPath: String { path + "/journal.jsonl" }
}

func testConversation(
  _ providers: [String: any ModelProvider], config: RoutingConfig? = nil, tools: [Tool] = [],
  approver: any Approver, journal: AuditJournal? = nil
) throws -> Conversation {
  let only = Route(name: "only", provider: providers.keys.sorted()[0], model: "m", effort: "low")
  let router = try Router(
    config: config ?? RoutingConfig(routes: ["only": only], use: ["conversation": "only"]),
    providers: providers)
  return try Conversation(
    system: "system", tools: tools, router: router, permissions: PermissionEngine(rules: []),
    approver: approver, journal: journal)
}

/// The event loop driven by hand: the test hands it each read, and whatever its timers and the conversation post.
struct LoopHarness {
  let device: ScriptedTerminal
  let clock = HandClock()
  let inbox = TuiInbox()
  var loop: EventLoop
  private var inputs: AsyncStream<TuiInput>.AsyncIterator

  init(
    device: ScriptedTerminal = ScriptedTerminal(), commands: any SlashCommandTable = TestCommands(),
    conversation: (TerminalApprover) throws -> Conversation
  ) throws {
    try self.init(device: device, making: { approver in (try conversation(approver), commands) })
  }

  /// The loop over the conversation and the commands that `make` gives.
  init(
    device: ScriptedTerminal = ScriptedTerminal(),
    making make: (TerminalApprover) throws -> (Conversation, any SlashCommandTable)
  ) throws {
    self.device = device
    let (made, commands) = try make(TerminalApprover(inbox: inbox, signer: testSigner))
    loop = EventLoop(
      device: device, inbox: inbox, conversation: made, commands: commands, clock: clock,
      clockOffsetWarningSeconds: 5)
    inputs = inbox.inputs.makeAsyncIterator()
  }

  init(provider: any ModelProvider, device: ScriptedTerminal = ScriptedTerminal(), tools: [Tool] = []) throws
  {
    try self.init(device: device) { approver in
      try testConversation(["p": provider], tools: tools, approver: approver)
    }
  }

  /// Hands the loop `text` as one read; false once the loop quits.
  mutating func read(_ text: String) async -> Bool {
    await read(Array(text.utf8))
  }

  /// Hands the loop `bytes` as one read, read now, or at `time` on the loop's clock.
  mutating func read(_ bytes: [UInt8], at time: Duration? = nil) async -> Bool {
    await loop.handle(.bytes(bytes, readAt: time ?? loop.now()))
  }

  /// Hands the loop what is posted to it, until it has handled one that `stop` matches; false once it quits.
  mutating func handle(until stop: (TuiInput) -> Bool) async -> Bool {
    while let input = await inputs.next() {
      guard await loop.handle(input) else { return false }
      if stop(input) { return true }
    }
    return false
  }

  /// Handles what is posted until the turn ends.
  mutating func finishTurn() async -> Bool {
    await handle { if case .conversation(.turnEnded) = $0 { true } else { false } }
  }

  mutating func fire(_ timer: TuiTimer, after duration: Duration) async -> Bool {
    clock.advance(by: duration)
    return await handle { if case .timer(timer, _) = $0 { true } else { false } }
  }
}

@Test(.timeLimit(.minutes(1))) func timersFlushAnEscapeAndEndAnIdlePaste() async throws {
  var harness = try LoopHarness(provider: HangingProvider())
  #expect(await harness.loop.start())
  #expect(await harness.read("go\r"))
  #expect(await harness.read("\u{1B}"))
  #expect(!harness.device.output.contains("interrupting"))

  #expect(await harness.fire(.escape, after: .milliseconds(50)))
  #expect(harness.device.output.contains("interrupting"))
  #expect(await harness.finishTurn())
  #expect(harness.device.output.contains("! interrupted\n"))

  #expect(await harness.read("\u{1B}[200~hello"))
  // The escape timer of that read comes due; the paste stays open.
  #expect(await harness.fire(.escape, after: .milliseconds(999)))
  #expect(!harness.device.output.contains("❯ hello"))
  #expect(await harness.fire(.paste, after: .milliseconds(1)))
  #expect(harness.device.output.contains("❯ hello"))
}

@Test(.timeLimit(.minutes(1))) func editorRefusalShowsANotice() async throws {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []))
  #expect(await harness.loop.start())
  let overCap = String(repeating: "a", count: KeyDecoder.maximumPasteBytes + 1)
  #expect(await harness.read("\u{1B}[200~\(overCap)\u{1B}[201~"))
  #expect(harness.device.output.contains("! paste too large; nothing was inserted\n"))

  let atCap = String(repeating: "a", count: LineEditor.maximumInputBytes)
  #expect(await harness.read("\u{1B}[200~\(atCap)\u{1B}[201~"))
  #expect(await harness.read("b"))
  #expect(harness.device.output.contains("! input too long; nothing was inserted\n"))
}

@Test(.timeLimit(.minutes(1))) func resizeWritesALineBreakThenForgetsRowsAndRedraws() async throws {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []))
  #expect(await harness.loop.start())
  #expect(await harness.read("one\u{1B}\rtwo"))
  harness.device.resize(columns: 50, rows: 20)

  #expect(await harness.loop.handle(.resized))

  var editor = LineEditor()
  for key in [Key.character("o"), .character("n"), .character("e"), .newline] { _ = editor.apply(key) }
  for character in "two" { _ = editor.apply(.character(character)) }
  var fresh = InputArea()
  #expect(
    harness.device.writes.last
      == "\r\n" + fresh.redraw(editor: editor, status: nil, width: 50, height: 20))
}

@Test(.timeLimit(.minutes(1))) func rendererColorFollowsTheDevice() async throws {
  func drawn(colorAllowed: Bool) async throws -> String {
    let provider = ScriptedProvider(turns: [[.textDelta("a **bold** word"), .stop(.endTurn)]])
    var harness = try LoopHarness(
      provider: provider, device: ScriptedTerminal(colorAllowed: colorAllowed))
    #expect(await harness.loop.start())
    #expect(await harness.read("go\r"))
    #expect(await harness.finishTurn())
    return harness.device.output
  }

  #expect(try await drawn(colorAllowed: true).contains("⏺ a \u{1B}[1m**bold**\u{1B}[0m word\n"))
  #expect(try await drawn(colorAllowed: false).contains("⏺ a **bold** word\n"))
  // The device turns color off for NO_COLOR, set to anything.
  #expect(
    try await drawn(colorAllowed: StandardTerminalDevice.colorAllowed(environment: ["NO_COLOR": ""]))
      .contains("⏺ a **bold** word\n"))
}

@Test(.timeLimit(.minutes(1))) func enterWithAPasteEndOrBeforePrintableBytesIsANewline() async throws {
  let provider = ScriptedProvider(turns: [[.stop(.endTurn)]])
  var harness = try LoopHarness(provider: provider)
  #expect(await harness.loop.start())

  #expect(await harness.read("\u{1B}[200~ab\u{1B}[201~\r"))
  #expect(await harness.read("c\rd"))
  #expect(provider.requests.isEmpty)
  #expect(harness.device.writes.last?.contains("❯ ab\r\n  c\r\n  d") == true)

  #expect(await harness.read("\r"))
  #expect(await harness.finishTurn())
  #expect(provider.requests.first?.messages.first?.parts == [.text("ab\nc\nd")])
}

@Test(.timeLimit(.minutes(1))) func controlCOnAnEmptyLineAsksThenQuitsWithinTwoSeconds() async throws {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []))
  #expect(await harness.loop.start())

  #expect(await harness.read("\u{03}"))
  #expect(harness.device.writes.last?.contains("press Ctrl-C again to quit") == true)
  #expect(await harness.fire(.controlC, after: .seconds(2)))
  #expect(harness.device.writes.last?.contains("press Ctrl-C again to quit") == false)

  #expect(await harness.read("\u{03}"))
  #expect(await harness.read("\u{03}") == false)
}

@Test(.timeLimit(.minutes(1))) func altLetterNeverInterruptsATurn() async throws {
  var harness = try LoopHarness(provider: HangingProvider())
  #expect(await harness.loop.start())
  #expect(await harness.read("go\r"))

  #expect(await harness.read("\u{1B}x"))
  #expect(await harness.fire(.escape, after: .milliseconds(50)))
  #expect(!harness.device.output.contains("interrupting"))
  #expect(!harness.device.output.contains("❯ x"))

  #expect(await harness.read("\u{1B}"))
  #expect(await harness.fire(.escape, after: .milliseconds(50)))
  #expect(harness.device.output.contains("interrupting"))
  #expect(await harness.finishTurn())
}

@Test(.timeLimit(.minutes(1))) func atMostOneRedrawPerRead() async throws {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []))
  #expect(await harness.loop.start())
  let before = harness.device.writes.count

  #expect(await harness.read("abc"))
  #expect(harness.device.writes.count == before + 1)

  // A notice and more typing in one read still make one write.
  let overCap = String(repeating: "a", count: KeyDecoder.maximumPasteBytes + 1)
  #expect(await harness.read("\u{1B}[200~\(overCap)\u{1B}[201~yz"))
  #expect(harness.device.writes.count == before + 2)
  #expect(harness.device.writes.last?.contains("! paste too large") == true)
  #expect(harness.device.writes.last?.contains("❯ abcyz") == true)
}

@Test(.timeLimit(.minutes(1))) func textStreamsAndToolCallsDrawOneLineEachThatControlOExpands() async throws {
  let jobID = String(repeating: "c", count: 64)
  let call = ToolCall(id: "1", name: "getJob", input: .object(["job_id": .string(jobID)]))
  let provider = ScriptedProvider(turns: [
    [
      .textDelta("Let me "), .textDelta("look.\nOne"), .textDelta(" moment"), .toolCall(call),
      .stop(.toolUse),
    ],
    [.textDelta("done"), .stop(.endTurn)],
  ])
  var harness = try LoopHarness(provider: provider, tools: [jobTool("getJob", .read, RecordingHandler())])
  #expect(await harness.loop.start())
  #expect(await harness.read("go\r"))
  #expect(await harness.finishTurn())

  let output = harness.device.output
  #expect(output.contains("⏺ Let me look.\n"))
  #expect(output.contains("  One moment\n"))
  let line = "getJob(job_id: \(jobID))"
  // Cut to the width, as each tool line is.
  #expect(output.contains("● \(line.prefix(77))…\n"))
  #expect(output.contains("⏺ done\n"))
  #expect(!output.contains(jobID))

  #expect(await harness.read("\u{0F}"))
  let expanded = try #require(harness.device.writes.last)
  #expect(expanded.contains("! getJob\n! {\"job_id\":\"\(jobID)\"}\n! → done\n"))
}

@Test(.timeLimit(.minutes(1))) func fallbackAndClockOffsetFeedTheStatusLine() async throws {
  let failing = ScriptedProvider(id: "a", turns: [[]], failAfter: [0: (events: 0, error: .unreachable)])
  let answering = ScriptedProvider(id: "b", turns: [[.textDelta("hi"), .stop(.endTurn)]])
  let config = RoutingConfig(
    routes: [
      "default": Route(name: "default", provider: "a", model: "m", effort: "low", fallback: "quick"),
      "quick": Route(name: "quick", provider: "b", model: "m", effort: "low"),
    ], use: ["conversation": "default"])
  var harness = try LoopHarness { approver in
    try testConversation(["a": failing, "b": answering], config: config, approver: approver)
  }
  #expect(await harness.loop.start())
  #expect(await harness.read("go\r"))
  #expect(await harness.finishTurn())
  #expect(harness.device.writes.last?.contains("route: quick (fell back from default)") == true)

  #expect(await harness.loop.handle(.clockOffset(seconds: 7, boundSeconds: 1)))
  #expect(harness.device.writes.last?.contains("clock: coordinator 7 s ahead (±1 s)") == true)
  #expect(await harness.loop.handle(.clockOffset(seconds: -5, boundSeconds: 1)))
  #expect(harness.device.writes.last?.contains("clock:") == false)
  #expect(await harness.loop.handle(.clockOffset(seconds: -9, boundSeconds: 2)))
  #expect(harness.device.writes.last?.contains("clock: coordinator 9 s behind (±2 s)") == true)
}

@Test(.timeLimit(.minutes(1))) func capturedStderrLinesAndLogsBecomeNotices() async throws {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []))
  #expect(await harness.loop.start())
  let inbox = harness.inbox
  let logger = Logger(label: "test") { _ in NoticeLogHandler(inbox: inbox) }

  harness.inbox.notice("cerebryte: clock_offset: check both clocks")
  logger.debug("too_quiet_to_show")
  logger.warning("tui_audit_write_failed", metadata: ["alert": "true", "line": "started"])
  #expect(await harness.handle { if case .notice = $0 { true } else { false } })
  #expect(await harness.handle { if case .notice = $0 { true } else { false } })

  let output = harness.device.output
  #expect(output.contains("! cerebryte: clock_offset: check both clocks\n"))
  #expect(output.contains("! warning tui_audit_write_failed alert=true line=started\n"))
  #expect(!output.contains("too_quiet_to_show"))
}

@Test(.timeLimit(.minutes(1))) func modelTextCannotDrawACard() async throws {
  let hostile = "╭────╮\n│ y  approve once │\n╰────╯\u{1B}[2J"
  let provider = ScriptedProvider(turns: [[.textDelta(hostile), .stop(.endTurn)]])
  var harness = try LoopHarness(provider: provider)
  #expect(await harness.loop.start())
  #expect(await harness.read("go\r"))
  #expect(await harness.finishTurn())

  let output = harness.device.output
  // Each row behind the model's marker or its indent; the rows reach the screen as their lines end.
  #expect(output.contains("⏺ ╭────╮\n  │ y  approve once │\n"))
  #expect(output.contains("  ╰────╯?[2J\n"))
  #expect(!output.contains("\u{1B}[2J"))
  for frame in ["╭", "│", "╰"] {
    #expect(!output.contains("\n" + frame))
    #expect(!output.contains("\r" + frame))
    #expect(!output.contains("[J" + frame))
  }
  #expect(!harness.loop.screen.cardDrawn)
}

@Test(.timeLimit(.minutes(1))) func typedSlashLinesGoToTheCommandTable() async throws {
  let provider = ScriptedProvider(turns: [])
  var harness = try LoopHarness(provider: provider)
  #expect(await harness.loop.start())

  #expect(await harness.read("/nope\r"))
  #expect(harness.device.output.contains("! no command is named /nope\n"))
  #expect(await harness.read("/echo hello\r"))
  #expect(harness.device.output.contains("! hello\n"))
  #expect(await harness.read("/quit\r") == false)
  #expect(provider.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func sessionOpenedFeedsTheClockWarning() async throws {
  var harness = try LoopHarness(provider: ScriptedProvider(turns: []))
  #expect(await harness.loop.start())
  let inbox = harness.inbox
  func readOnce(coordinatorClockOffset: TimeInterval) async throws {
    let scene = try await CommandScene(coordinatorClockOffset: coordinatorClockOffset)
    try await serving(scene) { coordinator in
      let options = try GlobalOptions.parse(
        ["--state-directory", scene.state.path, "--coordinator", coordinator])
      var environment = scene.environment(TestTerminal())
      environment.sessionOpened = inbox.sessionOpened
      let tools = ToolInvocations(
        global: options, environment: environment, logger: scene.log.logger, stateLockWaitMilliseconds: 100)
      _ = await tools.read { (invocation) async throws(Failure) in
        try await invocation.jobPage(state: nil, band: nil, limit: nil, cursor: nil).jobs.count
      }
    }
  }
  let isClockOffset = { (input: TuiInput) in if case .clockOffset = input { true } else { false } }

  try await readOnce(coordinatorClockOffset: 40)
  #expect(await harness.handle(until: isClockOffset))
  let warned = try #require(harness.device.writes.last)
  #expect(warned.contains("clock: coordinator 40 s ahead (±1 s)"))

  try await readOnce(coordinatorClockOffset: 0)
  #expect(await harness.handle(until: isClockOffset))
  #expect(harness.device.writes.last?.contains("clock:") == false)
}

/// A change that never ends, even when its task is cancelled, until it is released.
final class StuckHandler: ToolHandler {
  private struct State {
    var running = false
    var released = false
    var waiting: CheckedContinuation<Void, Never>?
  }

  private let state = Mutex(State())

  var isRunning: Bool { state.withLock { $0.running } }

  func run(_ input: JSONValue) async -> ToolOutcome {
    await withCheckedContinuation { continuation in
      let released = state.withLock { state in
        state.running = true
        if !state.released { state.waiting = continuation }
        return state.released
      }
      if released { continuation.resume() }
    }
    return .outcomeUnknown()
  }

  func release() {
    let waiting = state.withLock { state in
      state.released = true
      defer { state.waiting = nil }
      return state.waiting
    }
    waiting?.resume()
  }
}

@Test(.timeLimit(.minutes(1))) func quitGivesUpOnAChangeThatHasNotEndedFifteenSecondsLater() async throws {
  let directory = try JournalDirectory()
  let journal = try AuditJournal(path: directory.journalPath)
  let handler = StuckHandler()
  let call = ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")]))
  let provider = ScriptedProvider(turns: [[.toolCall(call), .stop(.toolUse)]])
  let inbox = TuiInbox()
  let clock = HandClock()
  let device = ScriptedTerminal(columns: 200)
  let conversation = try testConversation(
    ["p": provider], tools: [jobTool("cancelJob", .signedChange, handler)],
    approver: TerminalApprover(inbox: inbox, signer: testSigner), journal: journal)
  try await conversation.addSessionRule(
    PermissionRule(effect: .allow, tool: "cancelJob", match: [:], source: .session))
  let app = TuiApp(
    device: device, inbox: inbox, conversation: conversation, commands: TestCommands(), clock: clock,
    clockOffsetWarningSeconds: 5)
  let running = Task { await app.run() }
  try #require(await device.waitForOutput(containing: "❯ "))
  device.type("cancel it\r")
  try #require(await eventually { handler.isRunning })

  device.type("\u{04}")
  try #require(await eventually { clock.deadlines.contains(.seconds(15)) })
  #expect(await device.waitForOutput(containing: "waiting for the last change to finish…"))
  clock.advance(by: .seconds(15))

  #expect(await running.value == .done)
  #expect(
    device.output.contains(
      "! quit before the last change's outcome was known; check it with cerebryte status\n"))
  let journaled = try String(contentsOfFile: directory.journalPath, encoding: .utf8)
  #expect(journaled.split(separator: "\n").count == 1)
  #expect(journaled.contains("\"outcome\":\"started\""))
  handler.release()
}

/// Approves every call it is asked about.
struct ApprovesEverything: Approver {
  func approve(_ request: ApprovalRequest) async -> ApprovalDecision { .once }
}

/// A change's tool line shows the arguments the model gave, cut if it must be, and always the whole outcome with
/// the job it names: an unknown outcome must never look like a done one.
@Test(.timeLimit(.minutes(1)), arguments: [80, 40])
func changeToolLinesKeepTheirOutcomeWhole(width: Int) async throws {
  let id = String(repeating: "a", count: 64)
  let submit = ToolCall(id: "s", name: "submitDiagnostic", input: .object(["run_seconds": .integer(3)]))
  let cancel = ToolCall(id: "c", name: "cancelJob", input: .object(["job_id": .string(id)]))
  let cases: [(ToolCall, ToolOutcome, String)] = [
    (submit, .result(.object(["job_id": .string(id)]), untrusted: []), "done (job \(id))"),
    (submit, .outcomeUnknown(jobID: id), "outcome unknown (job \(id))"),
    (cancel, .result(.object(["state": .string("cancelled")]), untrusted: []), "done (job \(id))"),
  ]
  for (call, outcome, summary) in cases {
    let directory = try JournalDirectory()
    let journal = try AuditJournal(path: directory.journalPath)
    let submitTool = Tool(
      definition: ToolDefinition(
        name: "submitDiagnostic", description: "",
        parameters: [
          Parameter(name: "run_seconds", kind: .integer(min: 0, max: 60), required: false, description: ""),
          Parameter(name: "band", kind: .enumeration(["batch"]), required: false, description: ""),
        ],
        effect: .signedChange, touchPossible: false),
      handler: ClosureHandler { _ in outcome },
      resolve: { input in
        guard case .object(var members) = input else { return input }
        members["band"] = members["band"] ?? .string("batch")
        return .object(members)
      })
    let tools = [submitTool, jobTool("cancelJob", .signedChange, ClosureHandler { _ in outcome })]
    let provider = ScriptedProvider(turns: [[.toolCall(call), .stop(.toolUse)], [.stop(.endTurn)]])
    var harness = try LoopHarness(device: ScriptedTerminal(columns: width)) { _ in
      try testConversation(["p": provider], tools: tools, approver: ApprovesEverything(), journal: journal)
    }
    #expect(await harness.loop.start())
    #expect(await harness.read("go\r"))
    #expect(await harness.finishTurn())

    let output = harness.device.output
    let line = call.name == "cancelJob" ? "cancelJob(job_id:" : "submitDiagnostic(run_seconds:3)"
    let flat = output.filter { $0 != " " && $0 != "\n" }
    #expect(flat.contains("●" + line), "\(width) \(summary)")
    #expect(flat.contains("→" + summary.filter { $0 != " " }), "\(width) \(summary)")
    #expect(!output.contains("band"))
  }
}

/// While the app waits at quit, the status line says so, and no longer offers a second Ctrl-C.
@Test(.timeLimit(.minutes(1))) func quitWithTwoControlCsSaysItIsWaiting() async throws {
  let directory = try JournalDirectory()
  let journal = try AuditJournal(path: directory.journalPath)
  let handler = StuckHandler()
  let call = ToolCall(id: "1", name: "cancelJob", input: .object(["job_id": .string("j")]))
  let provider = ScriptedProvider(turns: [[.toolCall(call), .stop(.toolUse)]])
  let inbox = TuiInbox()
  let clock = HandClock()
  let device = ScriptedTerminal(columns: 200)
  let conversation = try testConversation(
    ["p": provider], tools: [jobTool("cancelJob", .signedChange, handler)], approver: ApprovesEverything(),
    journal: journal)
  let app = TuiApp(
    device: device, inbox: inbox, conversation: conversation, commands: TestCommands(), clock: clock,
    clockOffsetWarningSeconds: 5)
  let running = Task { await app.run() }
  try #require(await device.waitForOutput(containing: "❯ "))
  device.type("cancel it\r")
  try #require(await eventually { handler.isRunning })

  device.type("\u{03}")
  try #require(await device.waitForOutput(containing: "press Ctrl-C again to quit"))
  device.type("\u{03}")
  try #require(await eventually { clock.deadlines.contains(.seconds(15)) })
  #expect(await device.waitForOutput(containing: "waiting for the last change to finish…"))
  let lastWrite = try #require(device.writes.last)
  #expect(!lastWrite.contains("press Ctrl-C again to quit"))
  // Typed while it waits: read, and discarded.
  let asked = device.readsAsked
  device.type("ls\r")
  #expect(await eventually { device.readsAsked > asked })
  #expect(!device.output.contains("❯ ls"))

  handler.release()
  #expect(await running.value == .done)
}
