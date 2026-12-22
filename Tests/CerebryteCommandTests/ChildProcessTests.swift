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

/// The parent ignores the signal, as the terminal app does while it runs, and spawns from a dispatch thread, which
/// blocks signals. The child must inherit neither, so the signal it sends itself ends it. `trap -p` cannot show
/// this: the system's `sh` lists no signal that was ignored when it started.
@Test(.timeLimit(.minutes(1)), arguments: [SIGINT, SIGTERM, SIGHUP])
func childHasDefaultSignals(_ number: Int32) async throws {
  let previous = signal(number, SIG_IGN)
  defer { _ = signal(number, previous) }

  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "kill -\(number) $$; echo survived"], environment: ["PATH": "/usr/bin:/bin"],
    timeout: .seconds(10))

  #expect(ran.status == 128 + number)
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
