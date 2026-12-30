import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

/// The bound on a wait for a process to exit: one never told of an exit says so instead of waiting on.
@Test(.timeLimit(.minutes(1))) func aWaitForAnExitThatNeverComesEndsAtItsBound() async throws {
  let latch = ExitLatch()
  let waited = Task<Bool, any Error> { await latch.wait(within: .milliseconds(10)) }
  #expect(try await value(of: waited) == false)

  latch.record(3)
  #expect(await latch.wait(within: .zero))
  #expect(latch.status == 3)
}

#if os(macOS)
  /// A shell that ignores SIGTERM, says so, and sleeps: only SIGKILL ends it.
  private func launchDeafToTermination(
    in directory: TemporaryDirectory, keeping: AnyObject? = nil
  ) throws -> LaunchedExecutable {
    try LaunchedExecutable(
      executableAt: "/bin/sh", arguments: ["-c", "trap '' TERM; echo ready; exec sleep 600"],
      outputIn: directory, keeping: keeping)
  }

  /// Waits until the shell has said `ready`: until then it has not set its trap, and SIGTERM would end it.
  private nonisolated(nonsending) func waitUntilReady(_ process: LaunchedExecutable) async throws {
    let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
    while !process.output.contains("ready"), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(process.output.contains("ready"))
  }

  /// `stop()` suspends while the process ends, leaving its thread to other work: a task queued on the same actor
  /// runs before it returns. A process still there after SIGTERM is killed.
  @MainActor
  @Test(.timeLimit(.minutes(1))) func stopKillsAProcessThatIgnoresTerminationWithoutHoldingItsThread()
    async throws
  {
    // As late as the test's one-minute limit leaves room for, so that no slow runner fails a `stop()` that is
    // right: only a test about to run out of time reaches it.
    let backstopDeadline = ContinuousClock.now.advanced(by: .seconds(50))
    let directory = try TemporaryDirectory()
    let process = try launchDeafToTermination(in: directory)
    try await waitUntilReady(process)

    // A `stop()` with no bound on its wait would never send SIGKILL, and would hang the run rather than fail it.
    let pid = process.processIdentifier
    let backstop = Task.detached {
      guard (try? await Task.sleep(until: backstopDeadline, clock: .continuous)) != nil else { return false }
      kill(pid, SIGKILL)
      return true
    }
    var ranMeanwhile = false
    let other = Task { ranMeanwhile = true }
    try await process.stop()
    // Read before the next suspension, which would let the queued task run whatever `stop()` had done.
    #expect(ranMeanwhile)
    backstop.cancel()
    #expect(await !backstop.value, "stop() did not end the process itself")
    #expect(!process.isRunning)
    #expect(kill(process.processIdentifier, 0) == -1)
    await other.value
  }

  /// Records, when it is released, whether the process was gone by then.
  private final class ReleaseProbe {
    final class Seen: Sendable {
      let pid = Mutex<pid_t?>(nil)
      let goneAtRelease = Mutex<Bool?>(nil)
    }

    private let seen: Seen
    init(_ seen: Seen) { self.seen = seen }

    deinit {
      guard let pid = seen.pid.withLock({ $0 }) else { return }
      let gone = kill(pid, 0) == -1
      seen.goneAtRelease.withLock { $0 = gone }
    }
  }

  /// A process released while it runs is killed, and what it was given to keep is released only once it has exited.
  @Test(.timeLimit(.minutes(1))) func aReleasedExecutableKeepsWhatItWasGivenUntilItHasExited() async throws {
    let directory = try TemporaryDirectory()
    let seen = ReleaseProbe.Seen()
    do {
      let process = try launchDeafToTermination(in: directory, keeping: ReleaseProbe(seen))
      seen.pid.withLock { $0 = process.processIdentifier }
      try await waitUntilReady(process)
    }
    try await eventually { seen.goneAtRelease.withLock { $0 } != nil }
    #expect(seen.goneAtRelease.withLock { $0 } == true)
  }

  /// A test process that dies, here by SIGKILL, takes the executables it launched with it: nothing of its own runs
  /// to stop them. The helper is the exit test's process, which tells what it launched on its standard output.
  @Test(.timeLimit(.minutes(1))) func aLaunchedExecutableDoesNotOutliveAKilledTestProcess() async throws {
    let helper = try #require(
      await #expect(processExitsWith: .signal(SIGKILL), observing: [\.standardOutputContent]) {
        let serve = try serveStateDirectory()
        let process = try launchServe([], in: serve)
        try await process.lines { !$0.listeningAddresses.isEmpty }
        // Told as `-` if it is gone already, which the test below refuses to read as a start time.
        let started = startTime(of: process.processIdentifier).map(String.init) ?? "-"
        try FileHandle.standardOutput.write(
          contentsOf: Data(
            "\nlaunched \(process.processIdentifier) \(started) \(serve.directory.path)\n".utf8))
        // Held, and never left: releasing `process` would kill the executable, as its dying must not.
        withExtendedLifetime(process) {
          _ = kill(getpid(), SIGKILL)
          while true { pause() }
        }
      })
    let told = try #require(
      String(decoding: helper.standardOutputContent, as: UTF8.self)
        .firstMatch(of: /launched (\d+) (\d+) ([^\n]+)\n/))
    let pid = try #require(pid_t(told.1))
    let started = try #require(UInt64(told.2))
    defer { try? FileManager.default.removeItem(atPath: String(told.3)) }

    do {
      try await eventually { startTime(of: pid) != started }
    } catch {
      // Only the executable launched: by now its pid may be another process's.
      kill(pid, startedAt: started)
      throw error
    }
  }

  /// A test process that exits right after releasing running executables, as after its last tests, still removes
  /// the directories they were given to keep: it does not exit before their exits are reported. Several are
  /// released, so that one reported in time by chance does not hide the rest.
  @Test(.timeLimit(.minutes(1))) func aTestProcessExitingLeavesNoDirectoryOfAReleasedExecutable() async throws
  {
    let helper = try #require(
      await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
        for _ in 1...5 {
          let directory = try TemporaryDirectory()
          _ = try launchDeafToTermination(in: directory, keeping: directory)
          try FileHandle.standardOutput.write(contentsOf: Data("\nkept \(directory.path)\n".utf8))
        }
        exit(EXIT_SUCCESS)
      })
    let kept = String(decoding: helper.standardOutputContent, as: UTF8.self)
      .matches(of: /kept ([^\n]+)\n/).map { String($0.1) }
    #expect(kept.count == 5)
    let left = kept.filter { FileManager.default.fileExists(atPath: $0) }
    #expect(left.isEmpty)
    for path in left { try? FileManager.default.removeItem(atPath: path) }
  }

  /// The commands of every process running now, each with its arguments.
  private nonisolated(nonsending) func runningCommands() async throws -> String {
    let directory = try TemporaryDirectory()
    let ps = try LaunchedExecutable(
      executableAt: "/bin/ps", arguments: ["-axww", "-o", "command="], outputIn: directory)
    try #require(try await ps.exitStatus() == 0)
    return ps.output
  }

  /// The watchdog of a process that has ended leaves too, while the test still holds the process: its pipe is
  /// closed once the exit is reported. It is found by an argument only it still carries, its shell's.
  @Test(.timeLimit(.minutes(1))) func stoppingAProcessLeavesNoWatchdog() async throws {
    let marker = "watched-\(UUID().uuidString)"
    let directory = try TemporaryDirectory()
    let process = try LaunchedExecutable(
      executableAt: "/bin/sh", arguments: ["-c", "echo ready; exec sleep 600", marker], outputIn: directory)
    try await waitUntilReady(process)
    try #require(try await runningCommands().contains(marker))

    try await process.stop()

    try await eventually { try await !runningCommands().contains(marker) }
    withExtendedLifetime(process) {}
  }

  /// The executable reads nothing from the watchdog's pipe: its standard input is at its end from the start.
  @Test(.timeLimit(.minutes(1))) func aLaunchedExecutableReadsNothingFromStandardInput() async throws {
    let directory = try TemporaryDirectory()
    let process = try LaunchedExecutable(
      executableAt: "/bin/sh", arguments: ["-c", "cat; echo end"], outputIn: directory)

    #expect(try await process.exitStatus() == 0)
    #expect(process.output == "end\n")
  }

  /// A watchdog whose parent is not the process it was started for kills nothing, as when that process has ended
  /// and its PID may be another's. Its commands are run here in a subshell, where `$$` still names the outer shell,
  /// with standard input at its end from the start, so the watchdog looks at its parent at once.
  @Test(.timeLimit(.minutes(1))) func aWatchdogKillsOnlyTheParentItWasStartedFor() async throws {
    let directory = try TemporaryDirectory()
    let process = try LaunchedExecutable(
      executableAt: "/bin/sh", arguments: ["-c", "(\n\(endingWithItsParent)\nwait\n)\necho survived"],
      outputIn: directory)

    #expect(try await process.exitStatus() == 0)
    #expect(process.output == "survived\n")
  }

  /// A kill by a noted pid reaches it only while it is the process noted: one noted with another start time, as a
  /// process that took the pid after the noted one ended would have, is not signaled.
  @Test(.timeLimit(.minutes(1))) func aKillByANotedPidSignalsOnlyTheProcessNoted() async throws {
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["30"]
    try sleeper.run()
    defer { if sleeper.isRunning { _ = Darwin.kill(sleeper.processIdentifier, SIGKILL) } }
    let pid = sleeper.processIdentifier
    let started = try #require(startTime(of: pid))

    #expect(!kill(pid, startedAt: started + 1))
    #expect(!kill(pid, startedAt: started - 1))
    #expect(startTime(of: pid) == started)

    #expect(kill(pid, startedAt: started))
    sleeper.waitUntilExit()
    #expect(sleeper.terminationReason == .uncaughtSignal)
    #expect(sleeper.terminationStatus == SIGKILL)
  }
#endif
