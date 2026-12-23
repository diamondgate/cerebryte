import CerebryteAgent
import CerebryteClient
import CerebryteSessionClient
import CerebryteTerminal

/// One thing the terminal app reacts to.
enum TuiInput: Sendable {
  /// A read from the terminal, with when the device read it on the loop's clock (``EventLoop/now``): keys read
  /// before a card was drawn, or just after, were typed before the operator could read it.
  case bytes([UInt8], readAt: Duration)
  case inputEnded
  case resized
  case conversation(ConversationEvent)
  case timer(TuiTimer, generation: Int)
  /// A line for the operator from outside the conversation: what a tool call wrote to standard error, or a log line.
  case notice(String)
  /// A session opened with a coordinator whose clock is this far from this one's.
  case clockOffset(seconds: Int64, boundSeconds: Int64)
  case approval(PendingApproval)
  /// The call waiting for this answer was canceled.
  case approvalWithdrawn(ApprovalAnswer)
}

enum TuiTimer: Sendable {
  /// Input has been quiet for 50 ms, so an Escape on its own is a key of its own.
  case escape
  /// A paste has been open for a second with nothing more read.
  case paste
  /// The Ctrl-C that asked whether to quit was two seconds ago.
  case controlC
  /// The turn interrupted at quit has had its time to end.
  case outcome
}

/// Where everything the terminal app reacts to is posted, from any thread, to be handled one at a time in order.
final class TuiInbox: Sendable {
  let inputs: AsyncStream<TuiInput>
  private let continuation: AsyncStream<TuiInput>.Continuation

  init() {
    (inputs, continuation) = AsyncStream.makeStream()
  }

  /// False once the app has stopped, when nothing will handle `input`.
  @discardableResult func post(_ input: TuiInput) -> Bool {
    if case .terminated = continuation.yield(input) { return false }
    return true
  }

  /// For the lines a tool call writes to standard error, which are made safe for the terminal already.
  func notice(_ line: String) {
    post(.notice(line))
  }

  /// For `Environment.sessionOpened`.
  func sessionOpened(_ opened: OpenedSession) {
    post(.clockOffset(seconds: opened.clockOffsetSeconds, boundSeconds: opened.clockOffsetBoundSeconds))
  }

  func close() {
    continuation.finish()
  }
}

/// The terminal app's state and what each input does to it. One task hands it every input in turn, so the screen
/// and the editor have a single owner; each input ends in at most one write.
struct EventLoop {
  private struct Reply {
    var text = ""
    /// Where the text printed so far ends, after its last line break.
    var printedEnd: String.Index?
    var printedRows = 0
  }

  private struct ToolLine {
    var call: ToolCall
    var summary: String?
  }

  private static let escapeWait = Duration.milliseconds(50)
  private static let pasteWait = Duration.seconds(1)
  private static let quitWait = Duration.seconds(2)
  private static let outcomeWait = Duration.seconds(15)
  /// How long after a card is written keys are not taken as its answer: one already typed, or on its way, would
  /// answer a card the operator has not read.
  private static let cardGuard = Duration.milliseconds(400)
  private static let outcomeNotKnownAtQuit =
    "quit before the last change's outcome was known; check it with cerebryte status"
  private static let tooNarrow = "terminal too narrow to approve; widen it and ask again"

  private let device: any TerminalDevice
  private let inbox: TuiInbox
  private var conversation: Conversation
  private let commands: any SlashCommandTable
  private let clock: any Clock<Duration>
  private let clockOffsetWarningSeconds: Int64
  /// Nil when transcripts are off.
  private let keeper: ConversationKeeper?
  /// The time on `clock` since the loop was made, which every read and every card is stamped with.
  let now: @Sendable () -> Duration

  private(set) var screen: Screen
  private var editor = LineEditor()
  private var decoder = KeyDecoder()
  private var timers: [TuiTimer: (generation: Int, task: Task<Void, Never>)] = [:]
  private var timersStarted = 0
  /// Reads the running turn's events into the inbox.
  private var turn: Task<Void, Never>?
  private var interrupting = false
  private var quitAsked = false
  /// The app is quitting, and waits for the running turn to end.
  private var waitingAtQuit = false
  private var fallback: String?
  private var clockWarning: String?
  private var reply = Reply()
  private var lastTool: ToolLine?
  /// Calls waiting for an answer, the first of them on the screen when `cardShownAt` is set.
  private var approvals: [PendingApproval] = []
  /// When the first approval's card was written to the terminal.
  private var cardShownAt: Duration?
  /// The first approval's card is in the output not yet written. It counts as drawn once the write returns, so
  /// that a key read while the write is pending is typeahead.
  private var cardBeingDrawn = false
  /// When the last read was read: an Escape it leaves pending is that read's.
  private var lastReadAt = Duration.zero

  /// - Parameter keeper: what keeps each conversation in its transcript; nil when transcripts are off.
  init(
    device: any TerminalDevice, inbox: TuiInbox, conversation: Conversation, commands: any SlashCommandTable,
    clock: any Clock<Duration>, clockOffsetWarningSeconds: Int64, keeper: ConversationKeeper? = nil
  ) {
    self.device = device
    self.inbox = inbox
    self.conversation = conversation
    self.commands = commands
    self.clock = clock
    self.clockOffsetWarningSeconds = clockOffsetWarningSeconds
    self.keeper = keeper
    now = Self.elapsed(on: clock)
    screen = Screen(device: device)
  }

  private static func elapsed<C: Clock<Duration>>(on clock: C) -> @Sendable () -> Duration {
    let start = clock.now
    return { start.duration(to: clock.now) }
  }

  /// Shows what the conversation holds already and draws the input area, with `input` in the editor; false if the
  /// terminal cannot be written to.
  mutating func start(input: String = "") async -> Bool {
    await showHistory()
    restore(input)
    screen.setNeedsRedraw()
    return await flush()
  }

  /// Handles `input`; false once the app is to stop.
  mutating func handle(_ input: TuiInput) async -> Bool {
    var going = true
    switch input {
    case .bytes(let bytes, let readAt): going = await read(bytes, readAt: readAt)
    case .inputEnded: going = false
    case .resized:
      screen.noteResize()
      if cardShownAt != nil, screen.width < ApprovalPrompt.minimumWidth {
        decide(.decline, saying: Self.tooNarrow)
      }
      if let end = reply.printedEnd {
        reply.printedRows = screen.rows(of: .assistantText(String(reply.text[..<end]))).count
      }
    case .conversation(let event): show(event)
    case .timer(let timer, let generation):
      guard timers[timer]?.generation == generation else { return true }
      timers[timer] = nil
      going = await fire(timer)
    case .notice(let line): say(.notice(line))
    case .clockOffset(let seconds, let bound): noteClockOffset(seconds, bound: bound)
    case .approval(let pending):
      approvals.append(pending)
      showNextCard()
    case .approvalWithdrawn(let answer): withdraw(answer)
    }
    let wrote = await flush()
    if wrote, cardBeingDrawn {
      cardBeingDrawn = false
      cardShownAt = now()
    }
    return wrote && going
  }

  /// At quit: declines every call still waiting, interrupts the running turn and shows what it posts until it
  /// ends, so that a change in flight has its outcome on the screen and in the journal before the app stops. Gives
  /// up after `outcomeWait`, and says so. Keys read meanwhile are discarded.
  mutating func endTurn(reading inputs: inout AsyncStream<TuiInput>.AsyncIterator) async {
    approvals.forEach { $0.answer.give(.decline) }
    approvals = []
    cardShownAt = nil
    cardBeingDrawn = false
    guard turn != nil else { return }
    quitAsked = false
    cancel(.controlC)
    waitingAtQuit = true
    if !interrupting {
      interrupting = true
      await conversation.interrupt()
    }
    schedule(.outcome, after: Self.outcomeWait)
    screen.setNeedsRedraw()
    _ = await flush()
    while turn != nil, let input = await inputs.next() {
      switch input {
      case .conversation, .notice, .clockOffset, .resized: _ = await handle(input)
      case .approval(let pending): pending.answer.give(.decline)
      case .timer(.outcome, let generation) where timers[.outcome]?.generation == generation:
        timers[.outcome] = nil
        say(.notice(Self.outcomeNotKnownAtQuit))
        _ = await flush()
        return
      case .timer, .bytes, .inputEnded, .approvalWithdrawn: break
      }
    }
    cancel(.outcome)
  }

  /// Stops the timers and the turn, declines every call still waiting, and erases the input area.
  mutating func finish() async {
    timers.values.forEach { $0.task.cancel() }
    timers = [:]
    approvals.forEach { $0.answer.give(.decline) }
    approvals = []
    // Ending the turn's events interrupts the turn.
    turn?.cancel()
    turn = nil
    endReply()
    _ = await write(screen.close())
  }

  // MARK: Keys

  private mutating func read(_ bytes: [UInt8], readAt: Duration) async -> Bool {
    let keys = decoder.feed(bytes)
    schedule(.escape, after: Self.escapeWait)
    if decoder.isPasting {
      schedule(.paste, after: Self.pasteWait)
    } else {
      cancel(.paste)
    }
    lastReadAt = readAt
    guard let cardShownAt else { return await type(keys) }
    guard Self.answers(readAt: readAt, cardShownAt: cardShownAt) else {
      if !keys.isEmpty { say(.notice("typed ahead text discarded before the approval")) }
      return true
    }
    return await answer(with: keys)
  }

  private mutating func fire(_ timer: TuiTimer) async -> Bool {
    switch timer {
    case .escape:
      guard decoder.flushPendingEscape().contains(.escape) else { return true }
      // Typed before the card could be read, so not an answer to it.
      if let cardShownAt, !Self.answers(readAt: lastReadAt, cardShownAt: cardShownAt) { return true }
      return await pressEscape()
    case .paste:
      let keys = decoder.endUnterminatedPaste()
      // A card takes no paste.
      return cardShownAt == nil ? await type(keys) : true
    case .controlC:
      quitAsked = false
      screen.setNeedsRedraw()
      return true
    case .outcome:
      return true
    }
  }

  /// The keys of one read, typed into the editor.
  private mutating func type(_ keys: [Key]) async -> Bool {
    let keys = Self.withoutChords(keys)
    let pasted = keys.contains { if case .paste = $0 { true } else { false } }
    for (index, key) in keys.enumerated() {
      // Typed or pasted text that arrives with Enter in one read is text that holds a line break.
      let isText = pasted || keys[(index + 1)...].contains { if case .character = $0 { true } else { false } }
      guard await press(key == .enter && isText ? .newline : key) else { return false }
    }
    return true
  }

  /// `keys` without the Escapes the decoder read together with what followed them, and without the letter after
  /// one: such an Escape is a prefix, as Alt's is, so it never interrupts, and the letter of an Alt chord is not
  /// typed. Only an Escape left on its own when input goes quiet is a key.
  private static func withoutChords(_ keys: [Key]) -> [Key] {
    var kept: [Key] = []
    var afterEscape = false
    for key in keys {
      defer { afterEscape = key == .escape }
      if key == .escape { continue }
      if afterEscape, case .character = key { continue }
      kept.append(key)
    }
    return kept
  }

  private mutating func press(_ key: Key) async -> Bool {
    if key == .controlC, editor.text.isEmpty {
      if quitAsked { return false }
      quitAsked = true
      schedule(.controlC, after: Self.quitWait)
      screen.setNeedsRedraw()
      return true
    }
    if quitAsked {
      quitAsked = false
      cancel(.controlC)
    }
    screen.setNeedsRedraw()
    if key == .controlO {
      expandLastTool()
      return true
    }
    switch editor.apply(key) {
    case .submit(let text): return await submit(text)
    case .quit: return false
    case .refused:
      let isCutPaste = if case .paste(_, truncated: true) = key { true } else { false }
      let refusal = isCutPaste ? "paste too large" : "input too long"
      say(.notice(refusal + "; nothing was inserted"))
    case .interrupt, .none, .cleared, .historyChanged: break
    }
    return true
  }

  /// A lone Escape, or Ctrl-C at a card: it declines the call on the screen, and interrupts the turn.
  private mutating func pressEscape() async -> Bool {
    if quitAsked {
      quitAsked = false
      cancel(.controlC)
    }
    if cardShownAt != nil { decide(.decline) }
    guard turn != nil, !interrupting else { return true }
    interrupting = true
    screen.setNeedsRedraw()
    await conversation.interrupt()
    return true
  }

  private mutating func submit(_ text: String) async -> Bool {
    say(.operatorMessage(text))
    if text.hasPrefix("/") {
      switch await commands.run(String(text.dropFirst()), turnRunning: turn != nil) {
      case nil: say(.notice("no command is named \(text)"))
      case .notices(let lines): lines.forEach { say(.notice($0)) }
      case .newConversation(let fresh, let lines, let input):
        conversation = fresh
        lastTool = nil
        fallback = nil
        await showHistory()
        lines.forEach { say(.notice($0)) }
        restore(input)
      case .quit: return false
      }
      return true
    }
    guard turn == nil else {
      say(.notice("a turn is running; wait for its answer, or press Esc to interrupt it"))
      return true
    }
    fallback = nil
    let events = await conversation.send(text)
    let (inbox, keeper, conversation) = (inbox, keeper, conversation)
    turn = Task {
      for await event in events {
        keeper?.noted(event, in: conversation)
        inbox.post(.conversation(event))
      }
    }
    return true
  }

  /// Puts `text`, the operator's own from a transcript, in the editor, as a paste would.
  private mutating func restore(_ text: String) {
    guard !text.isEmpty else { return }
    if editor.apply(.paste(text, truncated: false)) == .refused {
      say(.notice("that text is too long to put back in the input"))
    }
  }

  /// Prints what a resumed conversation holds, as it was shown when it happened. How each call ended is not kept
  /// beyond whether its result was an error.
  private mutating func showHistory() async {
    var calls: [String: ToolCall] = [:]
    for message in await conversation.history {
      for part in message.parts {
        switch part {
        case .text(let text):
          // As when it was said: empty text prints no line.
          guard !text.isEmpty else { continue }
          say(message.role == .assistant ? .assistantText(text) : .operatorMessage(text))
        case .toolCall(let call): calls[call.id] = call
        case .toolResult(let id, _, let isError):
          guard let call = calls[id] else { continue }
          say(.toolCall(Self.line(call), outcome: isError ? "error" : "done"))
        }
      }
    }
  }

  // MARK: Approvals

  private mutating func showNextCard() {
    guard cardShownAt == nil, !cardBeingDrawn else { return }
    while let next = approvals.first {
      guard next.answer.given == nil else {
        approvals.removeFirst()
        continue
      }
      guard screen.width >= ApprovalPrompt.minimumWidth else {
        approvals.removeFirst()
        next.answer.give(.decline)
        say(.notice(Self.tooNarrow))
        continue
      }
      say(.approval(ApprovalPrompt.card(for: next.request, signer: next.signer, width: screen.width)))
      cardBeingDrawn = true
      return
    }
  }

  /// Whether a read can answer the card on the screen: one read before the card was written, or within
  /// `cardGuard` after, was typed before the operator could read it.
  private static func answers(readAt: Duration, cardShownAt: Duration) -> Bool {
    readAt >= cardShownAt + cardGuard
  }

  /// Answers the card on the screen with a read of one key, one of its choices. A read of more is ignored, since
  /// pasted or mistyped text holds choice letters too: only characters count, so a paste or Enter never answers.
  /// Ctrl-C declines, as Escape does, wherever it is in the read; Ctrl-D is ignored.
  private mutating func answer(with keys: [Key]) async -> Bool {
    guard let pending = approvals.first else { return true }
    let keys = Self.withoutChords(keys)
    if keys.contains(.controlC) { return await pressEscape() }
    guard !keys.isEmpty, keys != [.controlD] else { return true }
    guard keys.count == 1, case .character(let character) = keys[0],
      let choice = ApprovalPrompt.choice(for: character, in: pending.request)
    else {
      say(.notice("press one key to answer"))
      return true
    }
    switch choice {
    case .show: say(.approval(ApprovalPrompt.exactRequest(for: pending.request, signer: pending.signer)))
    case .decide(let decision): decide(decision)
    }
    return true
  }

  private mutating func decide(_ decision: ApprovalDecision, saying notice: String? = nil) {
    let pending = approvals.removeFirst()
    cardShownAt = nil
    if pending.answer.give(decision) { say(.notice(notice ?? ApprovalPrompt.describe(decision))) }
    showNextCard()
  }

  private mutating func withdraw(_ answer: ApprovalAnswer) {
    guard let index = approvals.firstIndex(where: { $0.answer === answer }) else { return }
    approvals.remove(at: index)
    if index == 0, cardShownAt != nil {
      cardShownAt = nil
      say(.notice("the call is no longer waiting for approval"))
    }
    showNextCard()
  }

  // MARK: The conversation

  private mutating func show(_ event: ConversationEvent) {
    switch event {
    case .text(let text): stream(text)
    case .toolStarted(let call):
      lastTool = ToolLine(call: call)
      say(.toolCall(Self.line(call)))
    case .toolFinished(let call, let summary):
      lastTool = ToolLine(call: call, summary: summary)
      say(.toolCall(Self.line(call), outcome: summary))
    case .notice(let text): say(.notice(text))
    case .routeFellBack(let from, let to):
      fallback = "route: \(to) (fell back from \(from))"
      screen.setNeedsRedraw()
    case .turnEnded(let outcome):
      endReply()
      turn = nil
      interrupting = false
      if let ending = Self.describe(outcome) { say(.notice(ending)) }
      screen.setNeedsRedraw()
    }
  }

  /// Prints the reply's lines as each one ends, so that a line is drawn once, whole.
  private mutating func stream(_ text: String) {
    reply.text += text
    // The line breaks the renderer breaks at, so that what is printed now begins what it prints later.
    guard let end = reply.text.lastIndex(where: { $0 == "\n" || $0 == "\r\n" }) else { return }
    printReply(upTo: end)
  }

  private mutating func endReply() {
    guard !reply.text.isEmpty else { return }
    printReply(upTo: reply.text.endIndex)
    reply = Reply()
  }

  private mutating func printReply(upTo end: String.Index) {
    let rows = screen.rows(of: .assistantText(String(reply.text[..<end])))
    screen.print(rows: rows.dropFirst(reply.printedRows))
    reply.printedRows = rows.count
    reply.printedEnd = end
  }

  /// Prints `block` after whatever of the reply is still unprinted.
  private mutating func say(_ block: Block) {
    endReply()
    screen.print(block)
  }

  private mutating func expandLastTool() {
    guard let lastTool else { return }
    let input = (try? lastTool.call.input.encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "?"
    say(.notice("\(lastTool.call.name) \(input)" + (lastTool.summary.map { " → \($0)" } ?? "")))
  }

  /// `name(key: value, …)`, with a string value unquoted.
  private static func line(_ call: ToolCall) -> String {
    func shown(_ value: JSONValue) -> String {
      if case .string(let text) = value { return text }
      return (try? value.encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "?"
    }
    guard case .object(let members) = call.input else { return "\(call.name)(\(shown(call.input)))" }
    let arguments = members.sorted { $0.key < $1.key }.map { "\($0.key): \(shown($0.value))" }
    return "\(call.name)(\(arguments.joined(separator: ", ")))"
  }

  private static func describe(_ outcome: TurnOutcome) -> String? {
    switch outcome {
    case .completed: nil
    case .interrupted: "interrupted"
    case .limitReached: "the turn stopped at its limit"
    case .refused(let category): "the model declined to answer" + (category.map { " (\($0))" } ?? "")
    case .failed(let reason): reason
    }
  }

  // MARK: The status line

  private mutating func noteClockOffset(_ seconds: Int64, bound: Int64) {
    screen.setNeedsRedraw()
    guard seconds.magnitude > clockOffsetWarningSeconds.magnitude else {
      clockWarning = nil
      return
    }
    clockWarning =
      "clock: coordinator \(seconds.magnitude) s \(seconds > 0 ? "ahead" : "behind") (±\(bound) s)"
  }

  private var status: String? {
    if waitingAtQuit { return "waiting for the last change to finish…" }
    if quitAsked { return "press Ctrl-C again to quit" }
    let parts = [interrupting ? "interrupting the turn…" : nil, fallback, clockWarning].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "  ")
  }

  // MARK: Output and timers

  private mutating func flush() async -> Bool {
    guard let output = screen.output(editor: editor, status: status) else { return true }
    return await write(output)
  }

  /// A terminal write can block, so it runs off Swift's shared pool.
  private func write(_ text: String) async -> Bool {
    let device = device
    do {
      try await Blocking.run { () throws(TerminalError) in try device.write(text) }
      return true
    } catch {
      return false
    }
  }

  /// Starts `timer` again: an earlier start that has not fired never will.
  private mutating func schedule(_ timer: TuiTimer, after delay: Duration) {
    timers[timer]?.task.cancel()
    timersStarted += 1
    timers[timer] = (
      timersStarted, Self.start(timer, generation: timersStarted, after: delay, on: clock, inbox: inbox)
    )
  }

  private mutating func cancel(_ timer: TuiTimer) {
    timers[timer]?.task.cancel()
    timers[timer] = nil
  }

  /// The deadline is taken now, not when the task first runs.
  private static func start<C: Clock<Duration>>(
    _ timer: TuiTimer, generation: Int, after delay: Duration, on clock: C, inbox: TuiInbox
  ) -> Task<Void, Never> {
    let deadline = clock.now.advanced(by: delay)
    return Task {
      do {
        try await clock.sleep(until: deadline, tolerance: nil)
      } catch {
        return
      }
      inbox.post(.timer(timer, generation: generation))
    }
  }
}
