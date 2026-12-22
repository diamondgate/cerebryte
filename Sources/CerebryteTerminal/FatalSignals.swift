#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Restores the terminal when a crash or `SIGQUIT` ends the program, then lets the signal reach whatever handled it
/// before, such as Swift's backtracer. A handler may not allocate or lock, so everything it needs is stored by
/// `takeOver`.
enum FatalSignals {
  private struct Terminal {
    var input: Int32
    var output: Int32
    var settings: termios
  }

  private static let numbers = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGQUIT]
  /// Room for every signal number, so that the handler can index by it.
  private static let signalCount = 128

  // Allocated once and never freed: a handler may still be running on another thread.
  private static nonisolated(unsafe) let terminal = UnsafeMutablePointer<Terminal>.allocate(capacity: 1)
  private static nonisolated(unsafe) let previous = UnsafeMutablePointer<sigaction>.allocate(
    capacity: signalCount)
  private static nonisolated(unsafe) let leave = UnsafeMutableBufferPointer<UInt8>.allocate(
    capacity: RawMode.leaveSequences.utf8.count)

  /// Call `handBack` before calling this again.
  static func takeOver(input: Int32, output: Int32, settings: termios) {
    terminal.initialize(to: Terminal(input: input, output: output, settings: settings))
    _ = leave.initialize(from: RawMode.leaveSequences.utf8)

    var action = sigaction()
    let handler: @convention(c) (Int32) -> Void = { number in
      let interrupted = errno
      FatalSignals.restoreTerminal()
      _ = sigaction(number, FatalSignals.previous + Int(number), nil)
      // Delivered when this returns: a signal that was sent would not recur by itself. Only to this thread, so
      // that a crash is reported where it happened. A dispatch worker refuses, but what reaches one is a fault,
      // which does recur.
      _ = pthread_kill(pthread_self(), number)
      errno = interrupted
    }
    #if canImport(Darwin)
      action.__sigaction_u.__sa_handler = handler
    #else
      action.__sigaction_handler.sa_handler = handler
    #endif
    sigemptyset(&action.sa_mask)
    action.sa_flags = SA_ONSTACK
    for number in numbers {
      // Read before the handler is in place, so that it never finds nothing to put back.
      _ = sigaction(number, nil, previous + Int(number))
      _ = sigaction(number, &action, nil)
    }
  }

  /// Puts back what each signal did before.
  static func handBack() {
    for number in numbers {
      _ = sigaction(number, previous + Int(number), nil)
    }
  }

  /// What the handler does to the terminal. Calls only what is safe in a signal handler.
  static func restoreTerminal() {
    _ = tcsetattr(terminal.pointee.input, TCSANOW, &terminal.pointee.settings)

    // Once, and without waiting on a terminal that has stopped reading.
    let output = terminal.pointee.output
    let flags = fcntl(output, F_GETFL)
    guard flags != -1, fcntl(output, F_SETFL, flags | O_NONBLOCK) != -1 else { return }
    _ = write(output, leave.baseAddress, leave.count)
    _ = fcntl(output, F_SETFL, flags)
  }
}
