import Dispatch
import Foundation
import Synchronization
import Testing

@testable import CerebryteTerminal

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// A pseudo-terminal, so that no test touches the terminal it runs in.
private final class PseudoTerminal {
  let master: Int32
  let slave: Int32

  init(columns: UInt16 = 80, rows: UInt16 = 24) throws {
    var master: Int32 = -1
    var slave: Int32 = -1
    var size = winsize()
    size.ws_col = columns
    size.ws_row = rows
    try #require(openpty(&master, &slave, nil, nil, &size) == 0)
    self.master = master
    self.slave = slave
    _ = fcntl(master, F_SETFL, O_NONBLOCK)
  }

  deinit {
    // The master first: closing a slave with output nobody has read can wait for it to drain.
    close(master)
    close(slave)
  }

  func attributes() throws -> termios {
    var attributes = termios()
    try #require(tcgetattr(slave, &attributes) == 0)
    return attributes
  }

  /// What has been written to the terminal since the last call.
  func output() -> String {
    var received: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 256)
    while true {
      let count = read(master, &buffer, buffer.count)
      guard count > 0 else { return String(decoding: received, as: UTF8.self) }
      received += buffer[..<count]
    }
  }

  /// Writes to the terminal, which nobody is reading, until it takes no more.
  func stallOutput() throws {
    let flags = fcntl(slave, F_GETFL)
    try #require(fcntl(slave, F_SETFL, flags | O_NONBLOCK) != -1)
    var filler = [UInt8](repeating: UInt8(ascii: "x"), count: 256)
    for size in [filler.count, 1] {
      while write(slave, &filler, size) > 0 {}
    }
    try #require(fcntl(slave, F_SETFL, flags) != -1)
  }

  func type(_ bytes: [UInt8]) throws {
    var bytes = bytes
    let count = bytes.count
    try #require(write(master, &bytes, count) == count)
  }
}

private func controlCharacter(_ attributes: termios, _ index: Int32) -> UInt8 {
  withUnsafeBytes(of: attributes.c_cc) { $0[Int(index)] }
}

private func expectSameSettings(_ restored: termios, _ original: termios) {
  // macOS sets PENDIN itself on returning to canonical mode, until the next input is processed.
  let ignored = tcflag_t(PENDIN)
  #expect(restored.c_lflag & ~ignored == original.c_lflag & ~ignored)
  #expect(restored.c_iflag == original.c_iflag)
  #expect(controlCharacter(restored, VMIN) == controlCharacter(original, VMIN))
  #expect(controlCharacter(restored, VTIME) == controlCharacter(original, VTIME))
}

/// What the process does on a signal, as the address of the handler.
private func disposition(of number: Int32) -> Int {
  var action = sigaction()
  sigaction(number, nil, &action)
  #if canImport(Darwin)
    return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
  #else
    return unsafeBitCast(action.__sigaction_handler.sa_handler, to: Int.self)
  #endif
}

private let fatalSignals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGQUIT]

/// The last signal the handler a test installed was given.
private nonisolated(unsafe) var signalReceived: Int32 = 0

/// Runs `body` with a handler of the test's own for each signal, and puts back what was there.
private func withHandlers(for numbers: [Int32], _ body: () throws -> Void) rethrows {
  let previous = numbers.map { signal($0) { signalReceived = $0 } }
  defer {
    for (number, handler) in zip(numbers, previous) { _ = signal(number, handler) }
  }
  try body()
}

/// Raises `number` on this thread, which as a dispatch worker may have it blocked.
private func raiseUnblocked(_ number: Int32) -> Int32 {
  var unblocked = sigset_t()
  var mask = sigset_t()
  sigemptyset(&unblocked)
  sigaddset(&unblocked, number)
  pthread_sigmask(SIG_UNBLOCK, &unblocked, &mask)
  defer { pthread_sigmask(SIG_SETMASK, &mask, nil) }
  return raise(number)
}

private let enterSequences = "\u{1B}[?2004h\u{1B}[?7l"
private let restoreSequences = "\u{1B}[?7h\u{1B}[?2004l"

/// Serialized because a terminal device changes what the whole process does on a signal.
@Suite(.timeLimit(.minutes(1)), .serialized)
struct RawModeTests {
  @Test(.timeLimit(.minutes(1))) func rawModeClearsCanonAndEcho() throws {
    let terminal = try PseudoTerminal()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)
    defer { rawMode.restore() }

    let attributes = try terminal.attributes()
    #expect(attributes.c_lflag & tcflag_t(ICANON | ECHO | ISIG | IEXTEN) == 0)
    #expect(attributes.c_iflag & tcflag_t(ICRNL | IXON) == 0)
    #expect(controlCharacter(attributes, VMIN) == 1)
    #expect(controlCharacter(attributes, VTIME) == 0)
  }

  @Test(.timeLimit(.minutes(1))) func rawModeKeepsOutputProcessing() throws {
    let terminal = try PseudoTerminal()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)
    defer { rawMode.restore() }

    let flags = tcflag_t(OPOST) | tcflag_t(ONLCR)
    #expect(try terminal.attributes().c_oflag & flags == flags)
  }

  @Test(.timeLimit(.minutes(1))) func bracketedPasteAndAutoWrapAreSetOnEntryAndResetOnRestore() throws {
    let terminal = try PseudoTerminal()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)
    #expect(terminal.output() == enterSequences)

    rawMode.restore()
    #expect(terminal.output() == restoreSequences)
  }

  @Test(.timeLimit(.minutes(1))) func restoreBringsBackOriginal() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)

    rawMode.restore()
    expectSameSettings(try terminal.attributes(), original)
  }

  /// Keys typed and not read when the terminal is given back are discarded, so the shell never runs them.
  @Test(.timeLimit(.minutes(1))) func restoreDiscardsUnreadInput() throws {
    let terminal = try PseudoTerminal()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)
    try terminal.type(Array("rm -rf x\n".utf8))
    var pending = pollfd(fd: terminal.slave, events: Int16(POLLIN), revents: 0)
    try #require(poll(&pending, 1, 10_000) == 1)

    rawMode.restore()

    var unread = pollfd(fd: terminal.slave, events: Int16(POLLIN), revents: 0)
    #expect(poll(&unread, 1, 0) == 0)
  }

  @Test(.timeLimit(.minutes(1))) func restoreIsIdempotent() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)
    rawMode.restore()
    _ = terminal.output()

    rawMode.restore()
    #expect(terminal.output() == "")
    expectSameSettings(try terminal.attributes(), original)
  }

  @Test(.timeLimit(.minutes(1))) func restoreDoesNotBlockOnStalledOutput() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    let rawMode = try RawMode(fileDescriptor: terminal.slave)
    try terminal.stallOutput()
    let flags = fcntl(terminal.slave, F_GETFL)

    // On a thread of its own, and timed from when that runs: a queue's thread can be seconds away while other
    // tests hold every core.
    let started = DispatchSemaphore(value: 0)
    let returned = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      started.signal()
      rawMode.restore()
      returned.signal()
    }
    started.wait()
    // A restore that waited for the output would never return, as nobody reads it.
    let prompt = returned.wait(timeout: .now() + 10) == .success
    #expect(prompt)
    expectSameSettings(try terminal.attributes(), original)
    #expect(fcntl(terminal.slave, F_GETFL) == flags)

    // Lets a restore that is still waiting finish before the terminal is closed.
    if !prompt {
      repeat { _ = terminal.output() } while returned.wait(timeout: .now() + 0.01) != .success
    }
  }

  @Test(.timeLimit(.minutes(1))) func writeAllDeliversEverythingToAFullNonBlockingTerminal() throws {
    let terminal = try PseudoTerminal()
    try terminal.stallOutput()
    try #require(fcntl(terminal.slave, F_SETFL, fcntl(terminal.slave, F_GETFL) | O_NONBLOCK) != -1)
    let text = String(repeating: "y", count: 100_000)

    let slave = terminal.slave
    let returned = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      #expect(throws: Never.self) { try writeAll(text, to: slave) }
      returned.signal()
    }
    var received = ""
    while returned.wait(timeout: .now() + 0.01) != .success { received += terminal.output() }
    received += terminal.output()

    #expect(received.count { $0 == "y" } == text.count)
  }

  @Test(.timeLimit(.minutes(1))) func writeAllReportsADescriptorThatCannotBeWritten() throws {
    let descriptor = open("/dev/null", O_RDONLY)
    try #require(descriptor != -1)
    defer { _ = close(descriptor) }

    #expect(throws: TerminalError.write(EBADF)) { try writeAll("x", to: descriptor) }
  }

  @Test(.timeLimit(.minutes(1))) func enteringAfterARestoreLeavesTheTerminalAsItWas() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    let rawMode = try RawMode(input: terminal.slave, output: terminal.slave)

    // What a signal that arrives while the terminal is being taken over does.
    rawMode.restore()
    try rawMode.enter()

    expectSameSettings(try terminal.attributes(), original)
    #expect(terminal.output() == restoreSequences)
  }

  @Test(.timeLimit(.minutes(1))) func aSecondDeviceIsRefusedWhileOneIsOpen() throws {
    let terminal = try PseudoTerminal()
    let other = try PseudoTerminal()
    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)

    try withExtendedLifetime(device) {
      let raw = try terminal.attributes()
      #expect(throws: TerminalError.alreadyOpen) {
        try StandardTerminalDevice.open(input: other.slave, output: other.slave)
      }
      #expect(other.output() == "")
      expectSameSettings(try terminal.attributes(), raw)
    }
  }

  @Test(.timeLimit(.minutes(1))) func aDeviceCanBeOpenedAgainAfterRelease() throws {
    let terminal = try PseudoTerminal()
    do {
      _ = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
    }
    _ = terminal.output()

    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
    withExtendedLifetime(device) { #expect(terminal.output() == enterSequences) }
  }

  @Test(.timeLimit(.minutes(1))) func rawModeRefusesAPipe() throws {
    var ends: [Int32] = [-1, -1]
    try #require(pipe(&ends) == 0)
    defer { ends.forEach { _ = close($0) } }

    #expect(throws: TerminalError.notATerminal) { try RawMode(fileDescriptor: ends[0]) }
  }

  @Test(.timeLimit(.minutes(1))) func notATerminalIsRefused() throws {
    let terminal = try PseudoTerminal()
    var ends: [Int32] = [-1, -1]
    try #require(pipe(&ends) == 0)
    defer { ends.forEach { _ = close($0) } }

    #expect(throws: TerminalError.notATerminal) {
      try StandardTerminalDevice.open(input: ends[0], output: terminal.slave)
    }
    #expect(throws: TerminalError.notATerminal) {
      try StandardTerminalDevice.open(input: terminal.slave, output: ends[1])
    }
    #expect(terminal.output() == "")
  }

  @Test(.timeLimit(.minutes(1))) func signalPathRestores() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
    _ = terminal.output()

    // Kept alive, so that releasing the device cannot be what restored the terminal.
    try withExtendedLifetime(device) {
      device.handleTerminatingSignal(restoringOnly: true)
      expectSameSettings(try terminal.attributes(), original)
      #expect(terminal.output() == restoreSequences)
    }
  }

  /// What the device is opened to run before a signal ends the process runs on that path, and only there.
  @Test(.timeLimit(.minutes(1))) func signalPathRunsWhatComesBeforeTheEnd() throws {
    let terminal = try PseudoTerminal()
    let runs = Mutex(0)
    do {
      let device = try StandardTerminalDevice.open(
        input: terminal.slave, output: terminal.slave, beforeEnding: { runs.withLock { $0 += 1 } })
      withExtendedLifetime(device) {
        #expect(runs.withLock { $0 } == 0)
        device.handleTerminatingSignal(restoringOnly: true)
        #expect(runs.withLock { $0 } == 1)
      }
    }
    #expect(runs.withLock { $0 } == 1)
  }

  @Test(.timeLimit(.minutes(1))) func terminatingSignalsAreTakenOverUntilTheDeviceIsReleased() throws {
    let terminal = try PseudoTerminal()
    let numbers = [SIGINT, SIGTERM, SIGHUP]
    // A handler of the test's own, to tell putting back apart from resetting to the default.
    let untouched = numbers.map { signal($0) { _ in } }
    defer {
      for (number, handler) in zip(numbers, untouched) { _ = signal(number, handler) }
    }
    let before = numbers.map(disposition)
    let ignored = unsafeBitCast(SIG_IGN, to: Int.self)

    do {
      let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
      withExtendedLifetime(device) {
        #expect(numbers.map(disposition) == [ignored, ignored, ignored])
      }
    }
    #expect(numbers.map(disposition) == before)
  }

  @Test(.timeLimit(.minutes(1))) func fatalSignalsAreTakenOverUntilTheDeviceIsReleased() throws {
    let terminal = try PseudoTerminal()
    try withHandlers(for: fatalSignals) {
      let before = fatalSignals.map(disposition)
      do {
        let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
        withExtendedLifetime(device) {
          #expect(zip(fatalSignals.map(disposition), before).allSatisfy { $0 != $1 })
        }
      }
      #expect(fatalSignals.map(disposition) == before)
    }
  }

  @Test(.timeLimit(.minutes(1))) func fatalSignalRestoreRestoresTheTerminal() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
    _ = terminal.output()
    let flags = fcntl(terminal.slave, F_GETFL)

    try withExtendedLifetime(device) {
      FatalSignals.restoreTerminal()
      #expect(try terminal.attributes().c_lflag & tcflag_t(ICANON) != 0)
      expectSameSettings(try terminal.attributes(), original)
      #expect(terminal.output() == restoreSequences)
      #expect(fcntl(terminal.slave, F_GETFL) == flags)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: fatalSignals)
  func fatalSignalRestoresThenReachesThePreviousHandler(number: Int32) throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    try withHandlers(for: [number]) {
      let previous = disposition(of: number)
      let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
      _ = terminal.output()
      signalReceived = 0

      try withExtendedLifetime(device) {
        #expect(raiseUnblocked(number) == 0)
        // From a dispatch worker, macOS delivers it to another thread, a moment later.
        let deadline = ContinuousClock.now + .seconds(5)
        while signalReceived != number && ContinuousClock.now < deadline { usleep(1000) }
        #expect(signalReceived == number)
        #expect(disposition(of: number) == previous)
        expectSameSettings(try terminal.attributes(), original)
        #expect(terminal.output() == restoreSequences)
      }
    }
  }

  @Test(.timeLimit(.minutes(1))) func droppingTheDeviceRestores() throws {
    let terminal = try PseudoTerminal()
    let original = try terminal.attributes()
    do {
      let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
      try device.write("hello")
    }

    #expect(terminal.output() == enterSequences + "hello" + restoreSequences)
    expectSameSettings(try terminal.attributes(), original)
  }

  @Test(.timeLimit(.minutes(1))) func sizeIsTheTerminals() throws {
    let terminal = try PseudoTerminal(columns: 100, rows: 30)
    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)

    #expect(device.size() == (columns: 100, rows: 30))
  }

  @Test(.timeLimit(.minutes(1))) func sizeOfAnUnsizedTerminalIsTheTraditionalOne() throws {
    let terminal = try PseudoTerminal(columns: 0, rows: 0)
    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)

    #expect(device.size() == (columns: 80, rows: 24))
  }

  @Test(.timeLimit(.minutes(1))) func bytesArriveAsTyped() async throws {
    let terminal = try PseudoTerminal()
    let device = try StandardTerminalDevice.open(input: terminal.slave, output: terminal.slave)
    var chunks = device.bytes(stampedBy: { .zero }).makeAsyncIterator()
    // Control-C and a carriage return, which a cooked terminal would act on or translate.
    try terminal.type([0x03, 0x0D])

    var received: [UInt8] = []
    while received.count < 2, let chunk = await chunks.next() {
      received += chunk.bytes
    }
    #expect(received == [0x03, 0x0D])
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ([String: String](), true),
      (["TERM": "xterm-256color"], true),
      (["TERM": "dumb"], false),
      (["NO_COLOR": "1"], false),
      (["NO_COLOR": ""], false),
    ])
  func colorFollowsTheEnvironment(environment: [String: String], allowed: Bool) {
    #expect(StandardTerminalDevice.colorAllowed(environment: environment) == allowed)
  }
}

/// Two brief writes at once, as two endings of the client warning together make, leave the descriptor as it was
/// found, though each changes it while it writes: neither puts back what the other had set.
@Test(.timeLimit(.minutes(1))) func briefWritesAtOncePutTheDescriptorBackAsItWas() throws {
  let descriptor = open("/dev/null", O_WRONLY)
  try #require(descriptor != -1)
  defer { close(descriptor) }
  // Only the flag a brief write changes: the system marks a descriptor written to among its flags too.
  let blocking = fcntl(descriptor, F_GETFL) & O_NONBLOCK
  #if canImport(Darwin)
    let raises = fcntl(descriptor, F_GETNOSIGPIPE)
  #endif
  let writers = DispatchGroup()

  for _ in 0..<8 {
    DispatchQueue.global().async(group: writers) {
      for _ in 0..<20_000 { writeBriefly(".", to: descriptor) }
    }
  }
  writers.wait()

  #expect(fcntl(descriptor, F_GETFL) & O_NONBLOCK == blocking)
  #if canImport(Darwin)
    #expect(fcntl(descriptor, F_GETNOSIGPIPE) == raises)
  #endif
}
