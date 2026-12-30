import Darwin

/// A terminal held quiet, echo and its own line handling off, while `credential set` reads a line from it, and
/// given back as it was however the read ends: by its end, or by a signal from outside, which the terminal's own
/// keys cannot send while its signals are off.
///
/// While the line is read, each signal that would stop or end the command is caught, as `readpassphrase(3)` catches
/// them. One whose default action ends it, `SIGINT`, `SIGQUIT`, `SIGTERM`, `SIGHUP`, `SIGPIPE`, `SIGUSR1`, `SIGUSR2`,
/// `SIGALRM`, `SIGVTALRM`, `SIGPROF`, `SIGXCPU` or `SIGXFSZ`, gives the terminal back and is raised again with its
/// default action, so the command ends as it would have, with the terminal as it was. One that
/// stops it, `SIGTSTP`, `SIGTTIN` or `SIGTTOU`, gives the terminal back and stops the command; once it is continued in
/// the foreground, the terminal is made quiet again and the prompt written again, and the read goes on where it was.
/// Giving the terminal back lets go of what was typed and not yet read, so none of it reaches what reads the
/// terminal next, and nothing typed while the command was stopped, or after, is ever shown. A signal the command was
/// started ignoring is left ignored, as a shell's background job or `nohup` asks. The handlers call only
/// `tcflush(3)`, `tcsetattr(3)`, `tcgetpgrp(3)`, `getpgrp(2)`, `write(2)`, `sigaction(2)` and `raise(3)`, which
/// POSIX lets a signal handler call, and read only what is set before they are installed. `SIGKILL` and `SIGSTOP`
/// cannot be caught, so after either the terminal stays quiet until it is reset, with `stty sane` or `reset`.
struct QuietTerminal: ~Copyable {
  /// The signals caught while the terminal is quiet, and those of them that stop the command.
  private static let ending = [
    SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGPIPE, SIGUSR1, SIGUSR2, SIGALRM, SIGVTALRM, SIGPROF, SIGXCPU,
    SIGXFSZ,
  ]
  private static let stopping = [SIGTSTP, SIGTTIN, SIGTTOU]
  private static var caught: [Int32] { ending + stopping }
  /// The longest prompt written.
  static let longestPrompt = 256

  private var previous: [(Int32, sigaction)] = []

  /// Makes `input`, a terminal whose modes are `saved`, quiet, catching the signals while it is, then writes
  /// `prompt` to `output`; nil when the terminal cannot be made quiet, with nothing changed.
  init?(_ input: Int32, saved: termios, prompt: [UInt8], on output: Int32) {
    guard prompt.count <= Self.longestPrompt else { return nil }
    var quiet = saved
    quiet.c_lflag &= ~tcflag_t(ECHO | ECHONL | ICANON | ISIG | IEXTEN)
    withUnsafeMutableBytes(of: &quiet.c_cc) {
      $0[Int(VMIN)] = 1
      $0[Int(VTIME)] = 0
    }
    let shared = quietTerminalShared
    shared.saved.pointee = saved
    shared.quiet.pointee = quiet
    shared.numbers[Shared.input] = input
    shared.numbers[Shared.output] = output
    shared.numbers[Shared.promptCount] = Int32(prompt.count)
    for (index, byte) in prompt.enumerated() { shared.prompt[index] = byte }
    shared.numbers[Shared.reading] = 1
    shared.numbers[Shared.isQuiet] = 0
    shared.numbers[Shared.stops] = 0
    shared.numbers[Shared.resumed] = 0
    shared.numbers[Shared.quietedAt] = 0
    for signal in Self.caught {
      var old = sigaction()
      guard sigaction(signal, nil, &old) == 0, !Self.isIgnored(old) else { continue }
      var action = sigaction()
      action.__sigaction_u = __sigaction_u(__sa_handler: quietTerminalHandler)
      // Restarted, so the read goes on once the handler returns, and not deferred, so the handler can raise the
      // signal again; every other caught signal waits until it returns.
      action.sa_flags = SA_RESTART | SA_NODEFER
      sigemptyset(&action.sa_mask)
      for other in Self.caught where other != signal { sigaddset(&action.sa_mask, other) }
      shared.actions[Int(signal)] = action
      _ = sigaction(signal, shared.actions + Int(signal), nil)
      previous.append((signal, old))
    }
    guard quietTerminalQuiet(shared, after: 0) else {
      giveBack()
      return nil
    }
  }

  deinit { giveBack() }

  /// How many times a signal stopped the command, or began to, while the line was read.
  var stops: Int32 { quietTerminalShared.numbers[Shared.stops] }

  /// Whether a read that failed with `error`, begun when ``stops`` was `before`, is to be read again: one a signal
  /// stopped the command during. A thread that blocks `SIGTTIN`, as a worker thread may, has a read it was in when
  /// the command stopped fail with `EIO` once it is continued, if that is before it is in the foreground again, as a
  /// shell may continue it first; the line goes on rather than end there. The read waits for the handler to be back
  /// from the stop and for the command to be in the foreground, and makes the terminal quiet again if the handler
  /// did not; false, ending the line, for any other failure, and once the terminal is gone.
  func readsAgain(afterFailingWith error: Int32, stopsBefore before: Int32) -> Bool {
    let shared = quietTerminalShared
    guard error == EIO || error == EINTR, stops != before else { return false }
    while shared.numbers[Shared.resumed] != stops || !quietTerminalIsForeground(shared) {
      guard tcgetpgrp(shared.numbers[Shared.input]) != -1 || errno == ENOTTY else { return false }
      usleep(10_000)
    }
    let resumed = shared.numbers[Shared.resumed]
    return shared.numbers[Shared.quietedAt] == resumed || quietTerminalQuiet(shared, after: resumed)
  }

  private static func isIgnored(_ action: sigaction) -> Bool {
    unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
  }

  /// Gives the terminal back as it was, ends the line the prompt began, and puts back the handlers there were. A
  /// handler that runs meanwhile gives the terminal back too, and quiets it no more.
  /// Gives the terminal back once: a failed init gives it back, and its deinit, which still runs, then finds it given.
  private func giveBack() {
    let shared = quietTerminalShared
    guard shared.numbers[Shared.reading] == 1 else { return }
    shared.numbers[Shared.reading] = 0
    quietTerminalGiveBack(shared)
    _ = write(shared.numbers[Shared.output], "\n", 1)
    for (signal, old) in previous {
      var old = old
      _ = sigaction(signal, &old, nil)
    }
  }

  /// What the handler reads: fixed places, allocated once, so reading them takes no lock and no allocation.
  struct Shared: @unchecked Sendable {
    static let input = 0
    static let output = 1
    static let promptCount = 2
    static let reading = 3
    /// The count of stops, and of those the handler is back from.
    static let stops = 4
    static let resumed = 5
    /// The count of stops when the terminal was last made quiet.
    static let quietedAt = 6
    static let isQuiet = 7
    static let count = 8

    let saved = UnsafeMutablePointer<termios>.allocate(capacity: 1)
    let quiet = UnsafeMutablePointer<termios>.allocate(capacity: 1)
    let numbers = UnsafeMutablePointer<Int32>.allocate(capacity: count)
    let prompt = UnsafeMutablePointer<UInt8>.allocate(capacity: QuietTerminal.longestPrompt)
    /// The handler's action for each signal, by its number.
    let actions = UnsafeMutablePointer<sigaction>.allocate(capacity: Int(NSIG))

    init() {
      saved.initialize(to: termios())
      quiet.initialize(to: termios())
      numbers.initialize(repeating: 0, count: Self.count)
      prompt.initialize(repeating: 0, count: QuietTerminal.longestPrompt)
      actions.initialize(repeating: sigaction(), count: Int(NSIG))
    }
  }
}

/// Made before any handler is installed, as ``QuietTerminal/init(_:saved:prompt:on:)`` reads it first.
private let quietTerminalShared = QuietTerminal.Shared()

/// Makes the terminal quiet, now, without waiting for what it shows to be read, which a terminal stopped by its stop
/// key never does; lets go of what was typed before, as it may have been shown; and writes the prompt. False if the
/// terminal could not be made quiet. `stops` is the count of stops it is quiet after.
private func quietTerminalQuiet(_ shared: QuietTerminal.Shared, after stops: Int32) -> Bool {
  let input = shared.numbers[QuietTerminal.Shared.input]
  guard tcsetattr(input, TCSANOW, shared.quiet) == 0 else { return false }
  shared.numbers[QuietTerminal.Shared.isQuiet] = 1
  shared.numbers[QuietTerminal.Shared.quietedAt] = stops
  _ = tcflush(input, TCIFLUSH)
  _ = write(
    shared.numbers[QuietTerminal.Shared.output], shared.prompt,
    Int(shared.numbers[QuietTerminal.Shared.promptCount]))
  return true
}

/// Whether the command is in the terminal's foreground, or the terminal is not the command's controlling terminal,
/// which has no foreground: one the command alone reads.
private func quietTerminalIsForeground(_ shared: QuietTerminal.Shared) -> Bool {
  let group = tcgetpgrp(shared.numbers[QuietTerminal.Shared.input])
  return group == getpgrp() || (group == -1 && errno == ENOTTY)
}

/// Gives the terminal back as it was, if it is quiet, letting go of what was typed and not yet read.
private func quietTerminalGiveBack(_ shared: QuietTerminal.Shared) {
  guard shared.numbers[QuietTerminal.Shared.isQuiet] == 1 else { return }
  let input = shared.numbers[QuietTerminal.Shared.input]
  _ = tcflush(input, TCIFLUSH)
  _ = tcsetattr(input, TCSANOW, shared.saved)
  shared.numbers[QuietTerminal.Shared.isQuiet] = 0
}

/// Gives the terminal back and raises the signal again with its default action. Back from a stop while the line is
/// still read, it catches the signal again and, in the foreground, makes the terminal quiet again and writes the
/// prompt again: continued in the background, the terminal is another's, and is left as it is. It leaves `errno` as
/// it found it, for the code it interrupted.
private let quietTerminalHandler: @convention(c) (Int32) -> Void = { signal in
  let interrupted = errno
  defer { errno = interrupted }
  let shared = quietTerminalShared
  quietTerminalGiveBack(shared)
  // Counted before the stop, so a read that fails once the command is continued knows it was stopped; told back
  // last, once the terminal is quiet again, so that read does not make it quiet a second time.
  let stop = shared.numbers[QuietTerminal.Shared.stops] &+ 1
  shared.numbers[QuietTerminal.Shared.stops] = stop
  var fallback = sigaction()
  fallback.__sigaction_u = __sigaction_u(__sa_handler: SIG_DFL)
  _ = sigaction(signal, &fallback, nil)
  _ = raise(signal)
  guard shared.numbers[QuietTerminal.Shared.reading] == 1 else { return }
  _ = sigaction(signal, shared.actions + Int(signal), nil)
  if quietTerminalIsForeground(shared) { _ = quietTerminalQuiet(shared, after: stop) }
  shared.numbers[QuietTerminal.Shared.resumed] = stop
}
