import CerebryteTestSupport
import Foundation
import Testing

@testable import cerebryte

@Test(.timeLimit(.minutes(1))) func childDoesNotInheritTheKey() async throws {
  let given = [
    "PATH": "/usr/bin:/bin", "KEPT": "1", "ANTHROPIC_API_KEY": "fake-\(UUID().uuidString)",
    "ANTHROPIC_AUTH_TOKEN": "fake-\(UUID().uuidString)", "CEREBRYTE_STATE_DIRECTORY": "/nowhere",
    "CEREBRYTE_LIVE_MODEL_TESTS": "0",
  ]

  let ran = try await ChildProcess.run("/usr/bin/env", [], environment: given, timeout: .seconds(10))

  #expect(ran.status == 0)
  let lines = String(decoding: ran.stdout, as: UTF8.self).split(separator: "\n").map(String.init).sorted()
  #expect(lines == ["KEPT=1", "PATH=/usr/bin:/bin"])
}

/// What the child is spawned with, read back from the attributes: this process's own signal handling is shared by
/// every test running in it, so no test changes it.
@Test(.timeLimit(.minutes(1))) func childHasDefaultSignals() throws {
  let read = try ChildProcess.withAttributes { attributes in
    var flags: Int16 = 0
    var defaults = sigset_t()
    var mask = sigset_t()
    let results = [
      posix_spawnattr_getflags(&attributes, &flags), posix_spawnattr_getsigdefault(&attributes, &defaults),
      posix_spawnattr_getsigmask(&attributes, &mask),
    ]
    let defaulted = (1..<NSIG).filter { sigismember(&defaults, $0) == 1 }
    let blocked = (1..<NSIG).filter { sigismember(&mask, $0) == 1 }
    return (results: results, flags: Int32(flags), defaulted: defaulted, blocked: blocked)
  }.get()

  #expect(read.results == [0, 0, 0])
  for flag in [POSIX_SPAWN_SETSIGDEF, POSIX_SPAWN_SETSIGMASK, POSIX_SPAWN_CLOEXEC_DEFAULT] {
    #expect(read.flags & flag == flag)
  }
  #expect(read.defaulted == [SIGHUP, SIGINT, SIGTERM].sorted())
  #expect(read.blocked.isEmpty)
  // In this process's group, so a Ctrl-C or a closed terminal reaches the child too.
  #expect(read.flags & POSIX_SPAWN_SETPGROUP == 0)
}

/// Spawned from a dispatch thread, which blocks signals, the child blocks none: the signal it sends itself ends it.
@Test(.timeLimit(.minutes(1))) func childBlocksNoSignal() async throws {
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "kill -INT $$; echo survived"], environment: ["PATH": "/usr/bin:/bin"],
    timeout: .seconds(10))

  #expect(ran.status == 128 + SIGINT)
  #expect(ran.stdout.isEmpty)
}

/// Asserts on what the kill did, not on how long it took: a test task resumes late when the process is busy with
/// the rest of the suite, so no elapsed-time bound holds across its suspensions.
@Test(.timeLimit(.minutes(1))) func childTimeoutKills() async throws {
  let directory = try TemporaryDirectory()
  let noted = directory.file("pid")
  let finished = directory.file("finished")
  // The shell notes its pid, then would run to the end of its sleep and note that it finished.
  let sleeping = "/bin/echo $$ > '\(noted)'; /bin/sleep 30 >/dev/null 2>&1; /bin/echo done > '\(finished)'"
  defer { killLeftover(pidFile: noted) }

  // Long enough that the child has noted its pid before it is killed, even on a loaded machine.
  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run("/bin/sh", ["-c", sleeping], environment: [:], timeout: .seconds(2))
  }

  let pid = try #require(
    (try? String(contentsOfFile: noted, encoding: .utf8)).flatMap { pid_t($0.dropLast()) })
  #expect(await isGone(pid, within: .seconds(30)))
  #expect(await neverAppears(finished, for: .seconds(2)))
}

@Test(.timeLimit(.minutes(1))) func childStatusAndOutputAreReported() async throws {
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "printf 'out'; printf 'err' >&2; exit 7"], environment: [:], timeout: .seconds(10))

  #expect(ran.status == 7)
  #expect(ran.stdout == Data("out".utf8))
}

@Test(.timeLimit(.minutes(1))) func childReadsNothing() async throws {
  let ran = try await ChildProcess.run("/bin/cat", [], environment: [:], timeout: .seconds(10))

  #expect(ran.status == 0)
  #expect(ran.stdout.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func childOutputOverTheCapIsRefused() async throws {
  let count = ChildProcess.outputLimit + 1
  await #expect(throws: ChildProcessFailure.outputTooLong) {
    try await ChildProcess.run(
      "/bin/sh", ["-c", "head -c \(count) /dev/zero"], environment: ["PATH": "/usr/bin:/bin"],
      timeout: .seconds(10))
  }
}

@Test(.timeLimit(.minutes(1))) func childOutputAtTheCapIsKept() async throws {
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "head -c \(ChildProcess.outputLimit) /dev/zero"],
    environment: ["PATH": "/usr/bin:/bin"],
    timeout: .seconds(10))

  #expect(ran.stdout.count == ChildProcess.outputLimit)
}

@Test(.timeLimit(.minutes(1))) func missingProgramCannotStart() async throws {
  await #expect(throws: ChildProcessFailure.cannotStart(ENOENT)) {
    try await ChildProcess.run("/nonexistent/program", [], environment: [:], timeout: .seconds(10))
  }
}

/// Whether `pid` is gone, polled for at most `limit`.
func isGone(_ pid: pid_t, within limit: Duration) async -> Bool {
  let deadline = ContinuousClock.now + limit
  while ContinuousClock.now < deadline {
    if kill(pid, 0) == -1 && errno == ESRCH { return true }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return kill(pid, 0) == -1 && errno == ESRCH
}

/// Whether nothing creates `path` for `duration`: a child that was killed before it finished never writes it.
func neverAppears(_ path: String, for duration: Duration) async -> Bool {
  let deadline = ContinuousClock.now + duration
  while ContinuousClock.now < deadline {
    if FileManager.default.fileExists(atPath: path) { return false }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return !FileManager.default.fileExists(atPath: path)
}

/// Kills the shell whose pid `pidFile` holds if a test left it running, whatever became of the test.
func killLeftover(pidFile: String) {
  if let pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap({ pid_t($0.dropLast()) }),
    isRunning(pid, as: "/bin/sh")
  {
    _ = kill(pid, SIGKILL)
  }
}

/// Whether `pid` is a `program` that a test started and may kill: a pid is checked before it is killed, since once
/// reaped it may be another process's.
func isRunning(_ pid: pid_t, as program: String) -> Bool {
  var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
  let length = proc_pidpath(pid, &path, UInt32(path.count))
  guard length > 0 else { return false }
  return String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) == program
}
