// Dispatch sources are safe to use from any thread, which the Linux module does not declare.
@preconcurrency import Dispatch
import Foundation
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// One read of what the person typed.
public struct TerminalRead: Equatable, Sendable {
  public var bytes: [UInt8]
  /// What the reader's clock said as the bytes were read.
  public var time: Duration

  public init(bytes: [UInt8], time: Duration) {
    self.bytes = bytes
    self.time = time
  }
}

/// The terminal a conversational client talks through.
public protocol TerminalDevice: Sendable {
  /// Writes all of `text`, or throws when the terminal can no longer be written to.
  func write(_ text: String) throws(TerminalError)
  func size() -> (columns: Int, rows: Int)
  /// What the person types, as it arrives, each read stamped with `now` as the device reads it, so that however
  /// long a read waits to be taken, its time is when it was typed. The stream ends when the terminal does. Take it
  /// once: two streams would share the input between them.
  func bytes(stampedBy now: @escaping @Sendable () -> Duration) -> AsyncStream<TerminalRead>
  /// One element after the terminal changes size, however many changes there were since the last was taken. Take
  /// it once.
  func resizes() -> AsyncStream<Void>
  var colorAllowed: Bool { get }
}

/// The process's own terminal, in raw mode from `open` until the device is released, the process exits, or a
/// signal ends it: `SIGINT`, `SIGTERM`, `SIGHUP`, `SIGQUIT` or a crash. It takes over those signals, so only one
/// can be open at a time. Before one of the first three ends the process, it runs what it was opened with to run
/// then.
public final class StandardTerminalDevice: TerminalDevice {
  private typealias Disposition = @convention(c) (Int32) -> Void

  private static let terminatingSignals = [SIGINT, SIGTERM, SIGHUP]
  /// The mode of the open device, to be restored if the process exits.
  private static let openMode = Mutex<RawMode?>(nil)
  private static let restoresAtExit: Void = {
    _ = atexit { StandardTerminalDevice.restoreTheOpenTerminal() }
  }()

  /// Whether the process is exiting (``beginExiting()``): under a lock that putting the terminating signals back
  /// takes too, so that neither undoes the other.
  private static let exiting = Mutex(false)

  /// Marks the process as exiting, as its exit handlers begin: from now on `SIGINT`, `SIGTERM` and `SIGHUP` are
  /// ignored, a device released leaves them so, and one that arrives while a device is open runs what that device
  /// was opened with, but does not end the process. So no signal cuts the exit handlers' work short, as a Ctrl-C
  /// or the terminal closing would, and the process must exit once it is done. Allocates nothing.
  public static func beginExiting() {
    exiting.withLock { exiting in
      exiting = true
      _ = signal(SIGINT, SIG_IGN)
      _ = signal(SIGTERM, SIG_IGN)
      _ = signal(SIGHUP, SIG_IGN)
    }
  }

  /// Puts the terminal of the open device, if there is one, back as it was, as its release would; it stays taken
  /// over until then. Nothing more is done when it was already put back.
  package static func restoreTheOpenTerminal() {
    openMode.withLock { $0?.restore() }
  }

  public let colorAllowed: Bool

  private let input: Int32
  private let output: Int32
  private let rawMode: RawMode
  private let resizeStream: AsyncStream<Void>
  private let resizeContinuation: AsyncStream<Void>.Continuation
  private let signalSources: [any DispatchSourceSignal]
  /// What each terminating signal did before, to be put back.
  private let previousDispositions: [(number: Int32, disposition: Disposition?)]
  private let beforeEnding: @Sendable () -> Void

  /// Takes over the terminal. Both descriptors must be one. `beforeEnding` runs when a terminating signal is about
  /// to end the process, once the terminal is restored.
  public static func open(
    input: Int32 = 0, output: Int32 = 1, beforeEnding: @escaping @Sendable () -> Void = {}
  ) throws(TerminalError) -> StandardTerminalDevice {
    guard isatty(input) == 1, isatty(output) == 1 else { throw .notATerminal }
    // Read under the lock, so that the settings cannot be those of a device that is about to be released.
    let rawMode = try openMode.withLock { (open) throws(TerminalError) -> RawMode in
      guard open == nil else { throw .alreadyOpen }
      let rawMode = try RawMode(input: input, output: output)
      open = rawMode
      return rawMode
    }
    // The signals are taken over first, so that one that arrives while entering raw mode still restores.
    let device = StandardTerminalDevice(
      input: input, output: output, rawMode: rawMode, beforeEnding: beforeEnding)
    try rawMode.enter()
    return device
  }

  private init(input: Int32, output: Int32, rawMode: RawMode, beforeEnding: @escaping @Sendable () -> Void) {
    self.input = input
    self.output = output
    self.rawMode = rawMode
    self.beforeEnding = beforeEnding
    colorAllowed = Self.colorAllowed(environment: ProcessInfo.processInfo.environment)
    _ = Self.restoresAtExit

    let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    resizeStream = stream
    resizeContinuation = continuation
    let resizeSource = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
    resizeSource.setEventHandler { continuation.yield() }

    // A signal source only observes, so the default action, which would end the process first, is turned off.
    previousDispositions = Self.terminatingSignals.map { ($0, signal($0, SIG_IGN)) }
    let terminatingSources = Self.terminatingSignals.map {
      DispatchSource.makeSignalSource(signal: $0, queue: .global())
    }
    signalSources = [resizeSource] + terminatingSources
    for (number, source) in zip(Self.terminatingSignals, terminatingSources) {
      source.setEventHandler { [weak self] in self?.handleTerminatingSignal(number) }
    }
    signalSources.forEach { $0.activate() }
    FatalSignals.takeOver(input: input, output: output, settings: rawMode.original)
  }

  deinit {
    rawMode.restore()
    FatalSignals.handBack()
    signalSources.forEach { $0.cancel() }
    Self.exiting.withLock { exiting in
      guard !exiting else { return }
      for (number, disposition) in previousDispositions {
        _ = signal(number, disposition)
      }
    }
    resizeContinuation.finish()
    // Last, so that another device cannot take the signals over before they are put back.
    Self.openMode.withLock { $0 = nil }
  }

  /// Restores the terminal and runs `beforeEnding`, then lets the signal do what it does by default, unless the
  /// process is exiting (``beginExiting()``). Tests pass `restoringOnly`, which stops short of that last step.
  func handleTerminatingSignal(_ number: Int32 = SIGTERM, restoringOnly: Bool = false) {
    rawMode.restore()
    beforeEnding()
    guard !restoringOnly else { return }
    // A process exiting ends once its exit handlers are done, which the signal would cut short.
    Self.exiting.withLock { exiting in
      guard !exiting else { return }
      _ = signal(number, SIG_DFL)
      // To the process, not `raise`: the thread running this handler is a dispatch worker, which takes no signals.
      _ = kill(getpid(), number)
    }
  }

  public func write(_ text: String) throws(TerminalError) {
    try writeAll(text, to: output)
  }

  /// 80 by 24 when the terminal does not say.
  public func size() -> (columns: Int, rows: Int) {
    var size = winsize()
    guard ioctl(output, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0, size.ws_row > 0 else {
      return (80, 24)
    }
    return (Int(size.ws_col), Int(size.ws_row))
  }

  public func bytes(stampedBy now: @escaping @Sendable () -> Duration) -> AsyncStream<TerminalRead> {
    Self.reads(from: input, stampedBy: now)
  }

  /// What `descriptor` gives, read as it becomes readable, each read stamped with `now` as it is read.
  static func reads(
    from descriptor: Int32, stampedBy now: @escaping @Sendable () -> Duration
  ) -> AsyncStream<TerminalRead> {
    AsyncStream { continuation in
      let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
      source.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(descriptor, &buffer, buffer.count)
        if count > 0 {
          continuation.yield(TerminalRead(bytes: Array(buffer[..<count]), time: now()))
        } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
          continuation.finish()
          source.cancel()
        }
      }
      continuation.onTermination = { _ in source.cancel() }
      source.activate()
    }
  }

  public func resizes() -> AsyncStream<Void> {
    resizeStream
  }

  /// Color is off when `NO_COLOR` is set, to anything, or the terminal is `dumb`.
  static func colorAllowed(environment: [String: String]) -> Bool {
    environment["NO_COLOR"] == nil && environment["TERM"] != "dumb"
  }
}
