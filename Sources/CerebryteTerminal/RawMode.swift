import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Why the terminal could not be taken over.
public enum TerminalError: Error, Equatable {
  case notATerminal
  /// The `errno` of the terminal call that failed.
  case termios(Int32)
}

/// A terminal that hands over each key as it is typed, without echo or signal keys, until restored. Output
/// processing stays on, so a line feed still starts a new line. Auto-wrap is off, so that no text can reach the
/// first column by running past the last.
public final class RawMode: Sendable {
  /// Bracketed paste on, auto-wrap off.
  private static let enter = "\u{1B}[?2004h\u{1B}[?7l"
  private static let leave = "\u{1B}[?7h\u{1B}[?2004l"

  private let inputDescriptor: Int32
  private let outputDescriptor: Int32
  private let original: termios
  private let restored = Mutex(false)

  public convenience init(fileDescriptor: Int32) throws(TerminalError) {
    try self.init(input: fileDescriptor, output: fileDescriptor)
  }

  /// For a terminal read through one descriptor and written through another.
  init(input: Int32, output: Int32) throws(TerminalError) {
    guard isatty(input) == 1 else { throw .notATerminal }
    var original = termios()
    guard tcgetattr(input, &original) == 0 else { throw .termios(errno) }

    var raw = original
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
    raw.c_iflag &= ~tcflag_t(ICRNL | IXON)
    withUnsafeMutableBytes(of: &raw.c_cc) { characters in
      characters[Int(VMIN)] = 1
      characters[Int(VTIME)] = 0
    }
    // Now, not after draining: a terminal that has stopped reading must not hang the program.
    guard tcsetattr(input, TCSANOW, &raw) == 0 else { throw .termios(errno) }

    inputDescriptor = input
    outputDescriptor = output
    self.original = original
    writeAll(Self.enter, to: output)
  }

  /// Puts the terminal back as it was found. Only the first call does anything.
  public func restore() {
    restored.withLock { restored in
      guard !restored else { return }
      restored = true
      writeAll(Self.leave, to: outputDescriptor)
      var original = original
      _ = tcsetattr(inputDescriptor, TCSANOW, &original)
    }
  }
}

/// Writes all of `text`, giving up only when the descriptor fails.
func writeAll(_ text: String, to descriptor: Int32) {
  var rest = Array(text.utf8)[...]
  while !rest.isEmpty {
    let count = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    if count > 0 {
      rest = rest.dropFirst(count)
    } else if errno != EINTR {
      return
    }
  }
}
