#if os(macOS)
  import Foundation

  extension PreflightSystem {
    /// This Mac: its own macOS version, administrator rights as running as root, and each program run with no
    /// shell and no standard input, its standard error discarded, and stopped if it has not exited within
    /// ``programDeadline``.
    public static let machine = PreflightSystem(
      macOSVersion: {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return MacOSVersion(
          major: version.majorVersion, minor: version.minorVersion, patch: version.patchVersion)
      },
      isAdministrator: { geteuid() == 0 },
      run: { program, arguments in await runProgram(program, arguments, deadline: programDeadline) })

    /// Longer than sntp's own waits, five tries of ``NodePreflight/sntpWaitSeconds`` each, and its name lookups.
    static let programDeadline = Duration.seconds(30)
  }

  /// `program` with `arguments` run to its exit: its status and standard output, or nil when it could not be
  /// started, was ended by a signal, or was still running at `deadline` and was stopped. Its output must fit the
  /// pipe, as the few lines systemsetup and sntp print do, since it is read once the program has exited: what the
  /// pipe holds then, without waiting on anything else that may hold it open.
  private func runProgram(_ program: String, _ arguments: [String], deadline: Duration) async
    -> ProgramResult?
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return nil
    }
    let end = ContinuousClock.now.advanced(by: deadline)
    while process.isRunning {
      guard ContinuousClock.now < end, (try? await Task.sleep(for: .milliseconds(50))) != nil else {
        stop(process)
        return nil
      }
    }
    let data = readHeld(output.fileHandleForReading.fileDescriptor)
    guard process.terminationReason == .exit else { return nil }
    return ProgramResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
  }

  /// What the pipe at `descriptor` holds now, read without blocking: up to its end, or until it would wait.
  private func readHeld(_ descriptor: Int32) -> Data {
    _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
      let count = read(descriptor, &buffer, buffer.count)
      if count > 0 {
        data.append(contentsOf: buffer[..<count])
      } else if count < 0, errno == EINTR {
        continue
      } else {
        return data
      }
    }
  }

  /// SIGTERM, then SIGKILL if it has not exited within 2 s, and the process reaped.
  private func stop(_ process: Process) {
    process.terminate()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    process.waitUntilExit()
  }
#endif
