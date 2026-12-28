import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Why the terminal could not be taken over.
public enum TerminalError: Error, Equatable {
  case notATerminal
  /// A `StandardTerminalDevice` is already open in this process.
  case alreadyOpen
  /// The `errno` of the terminal call that failed.
  case termios(Int32)
  /// The `errno` of the write to the terminal that failed.
  case write(Int32)
}

/// A terminal that hands over each key as it is typed, without echo or signal keys, until restored. Output
/// processing stays on, so a line feed still starts a new line. Auto-wrap is off, so that no text can reach the
/// first column by running past the last.
public final class RawMode: Sendable {
  /// Bracketed paste on, auto-wrap off.
  private static let enterSequences = "\u{1B}[?2004h\u{1B}[?7l"
  static let leaveSequences = "\u{1B}[?7h\u{1B}[?2004l"

  private let inputDescriptor: Int32
  private let outputDescriptor: Int32
  let original: termios
  private let restored = Mutex(false)

  public convenience init(fileDescriptor: Int32) throws(TerminalError) {
    try self.init(input: fileDescriptor, output: fileDescriptor)
    try enter()
  }

  /// For a terminal read through one descriptor and written through another. Only reads the settings: `enter`
  /// changes them, so that whoever must restore them can be ready first.
  init(input: Int32, output: Int32) throws(TerminalError) {
    guard isatty(input) == 1 else { throw .notATerminal }
    var original = termios()
    guard tcgetattr(input, &original) == 0 else { throw .termios(errno) }

    inputDescriptor = input
    outputDescriptor = output
    self.original = original
  }

  /// Puts the terminal into raw mode, unless it has been restored already.
  func enter() throws(TerminalError) {
    var raw = original
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
    raw.c_iflag &= ~tcflag_t(ICRNL | IXON)
    withUnsafeMutableBytes(of: &raw.c_cc) { characters in
      characters[Int(VMIN)] = 1
      characters[Int(VTIME)] = 0
    }
    // Under the lock, so that a restore on another thread cannot come first and then be undone. The result is
    // the `errno` of a failure, or nil with whether the settings changed.
    let (failure, entered): (Int32?, Bool) = restored.withLock { restored in
      guard !restored else { return (nil, false) }
      // Now, not after draining: a terminal that has stopped reading must not hang the program.
      return tcsetattr(inputDescriptor, TCSANOW, &raw) == 0 ? (nil, true) : (errno, false)
    }
    if let failure { throw .termios(failure) }
    guard entered else { return }

    do {
      try writeAll(Self.enterSequences, to: outputDescriptor)
    } catch {
      restore()
      throw error
    }
    // A restore during the write may have left these on.
    if restored.withLock({ $0 }) { writeBriefly(Self.leaveSequences, to: outputDescriptor) }
  }

  /// Puts the terminal back as it was found, without waiting on a terminal that has stopped reading: a signal that
  /// ends the program comes through here. Input typed and not read is discarded, so that it does not reach the
  /// shell as a command. Once the settings are back, later calls do nothing.
  public func restore() {
    restored.withLock { restored in
      guard !restored else { return }
      _ = tcflush(inputDescriptor, TCIFLUSH)
      // The settings first, which need nothing to be read. Left unmarked on failure, so a later call tries again.
      var original = original
      restored = tcsetattr(inputDescriptor, TCSANOW, &original) == 0
      writeBriefly(Self.leaveSequences, to: outputDescriptor)
    }
  }
}

/// Held by a brief write while it changes its descriptor and puts it back. The settings it changes belong to the open
/// file, which other descriptors share, so two at once, as two endings of the client warning together make, could
/// each put back what the other had set, and leave the shell's terminal not blocking after the client exits. No
/// caller holds it while taking another lock, and none writes briefly from a signal handler.
private let briefWrites = Mutex(())

/// Writes what the descriptor takes of `text` within 100 ms and drops the rest, failing quietly: on a descriptor
/// that is closed, or, on macOS, a pipe whose reader is gone, it writes nothing and does not end the process. One at
/// a time in the process: each waits out the writes ahead of it, at up to 100 ms each, as the lock is not fair and
/// so does not bound the wait to one writer's.
package func writeBriefly(_ text: String, to descriptor: Int32) {
  briefWrites.withLock { _ in writeBrieflyAlone(text, to: descriptor) }
}

private func writeBrieflyAlone(_ text: String, to descriptor: Int32) {
  // The flag is shared with whoever else holds the terminal, such as the shell, so it is put back.
  let flags = fcntl(descriptor, F_GETFL)
  guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1 else { return }
  defer { _ = fcntl(descriptor, F_SETFL, flags) }
  #if canImport(Darwin)
    // A write to a pipe whose reader is gone raises SIGPIPE at the process, which would end it: so the descriptor
    // raises none while this writes, and is put back after, as its flags are.
    let raises = fcntl(descriptor, F_GETNOSIGPIPE)
    guard raises != -1, fcntl(descriptor, F_SETNOSIGPIPE, 1) != -1 else { return }
    defer { _ = fcntl(descriptor, F_SETNOSIGPIPE, raises) }
  #endif

  let deadline = ContinuousClock.now + .milliseconds(100)
  var rest = Array(text.utf8)[...]
  while !rest.isEmpty && ContinuousClock.now < deadline {
    let count = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    if count > 0 {
      rest = rest.dropFirst(count)
    } else if errno == EAGAIN {
      _ = usleep(1000)
    } else if errno != EINTR {
      return
    }
  }
}

/// Writes all of `text`, waiting for room on a descriptor that does not block.
func writeAll(_ text: String, to descriptor: Int32) throws(TerminalError) {
  var rest = Array(text.utf8)[...]
  while !rest.isEmpty {
    let count = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    if count > 0 {
      rest = rest.dropFirst(count)
    } else if count == 0 || errno == EAGAIN || errno == EWOULDBLOCK {
      var writable = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
      guard poll(&writable, 1, -1) != -1 || errno == EINTR else { throw .write(errno) }
    } else if errno != EINTR {
      throw .write(errno)
    }
  }
}
