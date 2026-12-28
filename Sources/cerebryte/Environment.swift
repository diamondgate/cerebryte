import CerebryteAgent
import CerebryteClient
import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTerminal
import Foundation
import Logging
import Synchronization

/// Where a command writes: standard output for its answer, standard error for refusals, warnings and logs.
enum Stream: Sendable {
  case output
  case error
}

/// The command's terminal: what it writes, and the standard input it may read a bundle from.
protocol Terminal: Sendable {
  func write(_ text: String, to stream: Stream)
  /// The first line of standard input, without its line break; nil at its end.
  func readLine() -> String?
}

/// The process's own standard output, error and input.
struct StandardTerminal: Terminal {
  func write(_ text: String, to stream: Stream) {
    let handle = stream == .output ? FileHandle.standardOutput : FileHandle.standardError
    handle.write(Data(text.utf8))
  }

  func readLine() -> String? { Swift.readLine(strippingNewline: true) }
}

/// What a command runs with, given from outside so it can be run in a test as it runs in a shell.
struct Environment: Sendable {
  var terminal: any Terminal
  var variables: [String: String]
  var homeDirectory: String
  var wallClock: any VerifyingClock & SigningClock
  /// What the command sleeps on between polls.
  var sleeper: any Clock<Duration>
  /// How long it waits between polls of an enrollment or a job.
  var pollInterval: Duration
  /// Reaches the coordinator at an address.
  var connect: @Sendable (CoordinatorAddress, Logger) -> any SessionCarrier & EnrollmentTransport
  /// How long opening the client database waits for another process's lock on it.
  var stateLockWaitMilliseconds = StateDatabase.defaultBusyTimeoutMilliseconds
  /// What the command times each session handshake, and its read of the authority as it enrolls, on to measure the
  /// clock offset: a clock that never steps.
  var monotonic: any Clock<Duration> = ContinuousClock()
  /// Given each session a command opens, in place of the command's warning of the clock offset on standard error.
  var sessionOpened: (@Sendable (OpenedSession) -> Void)?
  /// Called once a change is signed, just before the client checks for an interrupt and sends it, so that a test can
  /// interrupt at exactly that point.
  var beforeSignedSend: (@Sendable () -> Void)?
  /// Where `tui credentials` keeps a provider's key: nil where there is none to use, as in a test that gives none.
  var genericPasswords: (any GenericPasswords)?
  /// Reads a secret from the terminal after showing the prompt it is given, without echoing it; nil when it cannot.
  /// Nil where there is no terminal to read from, as in a test that gives none.
  var readSecret: (@Sendable (String) -> Data?)?
  /// Takes over the terminal for `tui`: nil where there is none, when standard input or output is not a terminal or
  /// in a test that gives none. Whether there is one is known before it is taken over.
  var openTerminal: (@Sendable () throws(TerminalError) -> any TerminalDevice)?
  /// What `tui` sends a model provider's requests through: nil where there is none, as in a test that gives none.
  var modelTransport: (any ModelTransport)?

  /// The process's.
  static var standard: Environment {
    var environment = Environment(
      terminal: StandardTerminal(), variables: ProcessInfo.processInfo.environment,
      homeDirectory: NSHomeDirectory(), wallClock: UnguardedSystemClock(), sleeper: ContinuousClock(),
      pollInterval: .seconds(2),
      connect: { address, logger in APICarrier(address: address, logger: logger) })
    environment.genericPasswords = LoginKeychain()
    environment.readSecret = TuiCredentials.readSecret(prompt:)
    if isatty(0) == 1, isatty(1) == 1 { environment.openTerminal = tuiTerminal() }
    environment.modelTransport = URLSessionModelTransport()
    return environment
  }

  /// Takes over the process's terminal for `tui` with `open`, so that a terminating signal that ends the client
  /// first kills the groups of the credential helpers running, which a closed terminal does not hang up.
  static func tuiTerminal(
    killing groups: ChildGroups = .running,
    open:
      @escaping @Sendable (Int32, Int32, @escaping @Sendable () -> Void) throws(TerminalError) ->
      any TerminalDevice = StandardTerminalDevice.open
  ) -> @Sendable () throws(TerminalError) -> any TerminalDevice {
    { () throws(TerminalError) in try open(0, 1) { groups.killAll() } }
  }
}

/// Writes log lines to standard error as `level token key=value ...`, keys in order: the client's log tokens
/// (docs/operations.md, "The command-line client").
struct TerminalLogHandler: LogHandler {
  let terminal: any Terminal
  var logLevel: Logger.Level
  var metadata: Logger.Metadata = [:]

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    let fields = metadata.merging(event.metadata ?? [:]) { $1 }
    terminal.write(Self.line(event.level, event.message.description, fields), to: .error)
  }

  /// One log line as this handler writes it, for a line the client writes to standard error some other way.
  static func line(_ level: Logger.Level, _ message: String, _ metadata: Logger.Metadata) -> String {
    let fields = metadata.sorted { $0.key < $1.key }
      .map { " \(Text.printable($0.key))=\(Text.printable("\($0.value)"))" }
      .joined()
    return "\(level) \(Text.printable(message))\(fields)\n"
  }
}

/// Notes the clock offset the enrollment measured, from its `enrollment_clock_offset`, to tell the operator.
final class EnrollmentClockReading: Sendable {
  struct Reading: Equatable, Sendable {
    let offsetMilliseconds: Int64
    let boundMilliseconds: Int64
    let limitMilliseconds: Int64
  }

  private let reading = Mutex<Reading?>(nil)

  /// The latest reading, once the enrollment measured one.
  var latest: Reading? { reading.withLock { $0 } }

  var handler: any LogHandler { Handler(owner: self) }

  fileprivate func note(_ measured: Reading) { reading.withLock { $0 = measured } }

  private struct Handler: LogHandler {
    let owner: EnrollmentClockReading
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
      get { metadata[key] }
      set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
      guard event.message.description == "enrollment_clock_offset" else { return }
      let value = { (key: String) in event.metadata?[key].flatMap { Int64("\($0)") } }
      guard let offset = value("offset_milliseconds"), let bound = value("bound_milliseconds"),
        let limit = value("limit_milliseconds")
      else { return }
      owner.note(Reading(offsetMilliseconds: offset, boundMilliseconds: bound, limitMilliseconds: limit))
    }
  }
}

/// Notes the reason of the last `enrollment_failed` the enrollment logged, to tell the operator why it ended.
final class EnrollmentEnding: Sendable {
  private let reason = Mutex<String?>(nil)

  /// The reason, once an enrollment ended.
  var lastReason: String? { reason.withLock { $0 } }

  var handler: any LogHandler { Handler(ending: self) }

  fileprivate func note(_ ended: String) { reason.withLock { $0 = ended } }

  private struct Handler: LogHandler {
    let ending: EnrollmentEnding
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
      get { metadata[key] }
      set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
      guard event.message.description == "enrollment_failed" else { return }
      ending.note(event.metadata?["reason"].map { "\($0)" } ?? ProblemReason.unrecognized)
    }
  }
}
