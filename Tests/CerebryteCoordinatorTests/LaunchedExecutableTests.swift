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

  /// `stop()` suspends while the process ends, leaving its thread to other work: a task queued on the same actor
  /// runs before it returns. A process still there after SIGTERM is killed.
  @MainActor
  @Test(.timeLimit(.minutes(1))) func stopKillsAProcessThatIgnoresTerminationWithoutHoldingItsThread()
    async throws
  {
    let directory = try TemporaryDirectory()
    let process = try launchDeafToTermination(in: directory)
    let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
    while !process.output.contains("ready"), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(process.output.contains("ready"))

    // A `stop()` with no bound on its wait would never send SIGKILL, and would hang the run rather than fail it.
    let pid = process.processIdentifier
    let backstop = Task.detached {
      guard (try? await Task.sleep(for: testWaitLimit)) != nil else { return false }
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
        try FileHandle.standardOutput.write(
          contentsOf: Data("\nlaunched \(process.processIdentifier) \(serve.directory.path)\n".utf8))
        // Held, and never left: releasing `process` would kill the executable, as its dying must not.
        withExtendedLifetime(process) {
          _ = kill(getpid(), SIGKILL)
          while true { pause() }
        }
      })
    let told = try #require(
      String(decoding: helper.standardOutputContent, as: UTF8.self)
        .firstMatch(of: /launched (\d+) ([^\n]+)\n/))
    let pid = try #require(pid_t(told.1))
    defer { try? FileManager.default.removeItem(atPath: String(told.2)) }

    do {
      try await eventually { kill(pid, 0) == -1 }
    } catch {
      kill(pid, SIGKILL)
      throw error
    }
  }
#endif
