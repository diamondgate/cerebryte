import CerebryteAgent
import CerebryteTerminal
import Logging

/// What the operator can type after a slash in the editor. Only the operator's own submitted lines reach it.
protocol SlashCommandTable: Sendable {
  /// Runs the command that `line`, given without its slash, names; nil when no command has that name.
  /// `turnRunning` is whether the conversation is answering.
  func run(_ line: String, turnRunning: Bool) async -> SlashCommandOutcome?
}

enum SlashCommandOutcome: Sendable {
  /// Lines to show the operator.
  case notices([String])
  /// The app goes on with `conversation`, a new one, once it shows the lines, with `input` in the editor.
  case newConversation(Conversation, notices: [String], input: String = "")
  case quit
}

/// The conversational client on the terminal: reads keys, shows the conversation, and asks the operator about
/// each call the rules leave to them.
///
/// The conversation's approver must be a `TerminalApprover` on the same `inbox`. So must be the stderr lines of its
/// tool calls (``TuiInbox/notice(_:)``), its logger (``NoticeLogHandler``) and the session-opened seam
/// (``TuiInbox/sessionOpened(_:)``): nothing else may write to the terminal while the app draws on it.
final class TuiApp: Sendable {
  private let device: any TerminalDevice
  private let inbox: TuiInbox
  private let conversation: Conversation
  private let commands: any SlashCommandTable
  private let clock: any Clock<Duration>
  private let clockOffsetWarningSeconds: Int64
  private let keeper: ConversationKeeper?
  private let startingInput: String

  /// - Parameters:
  ///   - clock: what the escape, paste and quit timers run on.
  ///   - clockOffsetWarningSeconds: beyond this the status line warns of the coordinator's clock offset.
  ///   - keeper: what keeps each conversation in its transcript; nil when transcripts are off.
  ///   - input: text to start the editor with.
  init(
    device: any TerminalDevice, inbox: TuiInbox, conversation: Conversation, commands: any SlashCommandTable,
    clock: any Clock<Duration>, clockOffsetWarningSeconds: Int64, keeper: ConversationKeeper? = nil,
    input: String = ""
  ) {
    self.device = device
    self.inbox = inbox
    self.conversation = conversation
    self.commands = commands
    self.clock = clock
    self.clockOffsetWarningSeconds = clockOffsetWarningSeconds
    self.keeper = keeper
    startingInput = input
  }

  /// Runs until the operator quits or the terminal ends, and then until the turn running then ends, for a while. Runs
  /// once.
  func run() async -> ExitStatus {
    var loop = EventLoop(
      device: device, inbox: inbox, conversation: conversation, commands: commands, clock: clock,
      clockOffsetWarningSeconds: clockOffsetWarningSeconds, keeper: keeper)
    let device = device
    let inbox = inbox
    let now = loop.now
    let reading = Task {
      for await read in device.bytes(stampedBy: now) { inbox.post(.bytes(read.bytes, readAt: read.time)) }
      inbox.post(.inputEnded)
    }
    let resizing = Task {
      for await _ in device.resizes() { inbox.post(.resized) }
    }
    var inputs = inbox.inputs.makeAsyncIterator()
    if await loop.start(input: startingInput) {
      while let input = await inputs.next() {
        guard await loop.handle(input) else { break }
      }
    }
    // Read until the turn ends, so that keys typed while it does are discarded here, not left for the shell.
    await loop.endTurn(reading: &inputs)
    reading.cancel()
    resizing.cancel()
    inbox.close()
    await loop.finish()
    await keeper?.close()
    return .done
  }
}

/// Hands each log line at `notice` or above to the app as a notice, as the CLI writes it to standard error
/// (`level token key=value ...`), and drops the rest: a line written to the terminal itself would be drawn over the
/// screen.
struct NoticeLogHandler: LogHandler {
  let inbox: TuiInbox
  var logLevel = Logger.Level.notice
  var metadata: Logger.Metadata = [:]

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    let fields = metadata.merging(event.metadata ?? [:]) { $1 }
      .sorted { $0.key < $1.key }
      .map { " \(SafeText.printable($0.key))=\(SafeText.printable("\($0.value)"))" }
      .joined()
    inbox.notice("\(event.level) \(SafeText.printable(event.message.description))\(fields)")
  }
}
