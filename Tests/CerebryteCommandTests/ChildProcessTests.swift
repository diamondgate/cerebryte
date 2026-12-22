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
    var group = pid_t(-1)
    let results = [
      posix_spawnattr_getflags(&attributes, &flags), posix_spawnattr_getsigdefault(&attributes, &defaults),
      posix_spawnattr_getsigmask(&attributes, &mask), posix_spawnattr_getpgroup(&attributes, &group),
    ]
    let defaulted = (1..<NSIG).filter { sigismember(&defaults, $0) == 1 }
    let blocked = (1..<NSIG).filter { sigismember(&mask, $0) == 1 }
    return (results: results, flags: Int32(flags), defaulted: defaulted, blocked: blocked, group: group)
  }.get()

  #expect(read.results == [0, 0, 0, 0])
  for flag in [
    POSIX_SPAWN_SETSIGDEF, POSIX_SPAWN_SETSIGMASK, POSIX_SPAWN_CLOEXEC_DEFAULT, POSIX_SPAWN_SETPGROUP,
  ] {
    #expect(read.flags & flag == flag)
  }
  #expect(read.defaulted == [SIGHUP, SIGINT, SIGTERM].sorted())
  #expect(read.blocked.isEmpty)
  #expect(read.group == 0)
}

/// Spawned from a dispatch thread, which blocks signals, the child blocks none: the signal it sends itself ends it.
@Test(.timeLimit(.minutes(1))) func childBlocksNoSignal() async throws {
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "kill -INT $$; echo survived"], environment: ["PATH": "/usr/bin:/bin"],
    timeout: .seconds(10))

  #expect(ran.status == 128 + SIGINT)
  #expect(ran.stdout.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func childTimeoutKills() async throws {
  let started = ContinuousClock.now

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run("/bin/sleep", ["30"], environment: [:], timeout: .milliseconds(200))
  }

  #expect(ContinuousClock.now - started < .seconds(2))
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
