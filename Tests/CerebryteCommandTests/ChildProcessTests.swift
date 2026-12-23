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

@Test(.timeLimit(.minutes(1))) func childTimeoutKillsWhatItStarted() async throws {
  let tree = try ForkingChild()
  defer { tree.killLeftovers() }

  // Long enough that the whole tree has started before it is killed, even on a loaded machine: it starts within
  // 64 ms here while three test shards run beside it.
  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run("/bin/sh", tree.arguments, environment: [:], timeout: .seconds(5))
  }

  let pids = try #require(tree.pids)
  #expect(await areGone([pids.child, pids.grandchild, pids.sleeper], within: .seconds(20)))
  #expect(await neverAppears(tree.finished, for: .seconds(2)))
}

/// The grandchild and its sleeper hold the child's output open, so the run could end only once they did: after the
/// 30 s sleep, with `finished` written. It ends at the cancel only if they are killed too. The bound is that marker,
/// not elapsed time, which a test task resumed late stretches.
@Test(.timeLimit(.minutes(1))) func childCanceledKillsWhatItStarted() async throws {
  let tree = try ForkingChild()
  defer { tree.killLeftovers() }
  let arguments = tree.arguments
  let running = Task {
    try await ChildProcess.run("/bin/sh", arguments, environment: [:], timeout: .seconds(60))
  }
  // Long, as a spawn waits behind the rest of the suite under load.
  let pids = try await tree.started(within: .seconds(45))

  running.cancel()
  await #expect(throws: ChildProcessFailure.canceled) { try await running.value }

  #expect(await areGone([pids.child, pids.grandchild, pids.sleeper], within: .seconds(20)))
  #expect(await neverAppears(tree.finished, for: .seconds(2)))
}

/// A sleeper whose parent exited is no longer the child's descendant, so it is not found, and it still holds the
/// child's output open. The run ends at the cancel all the same, without waiting for the end of that output: the
/// sleeper, which sleeps for 40 s, is still running once it has. The sleeper ends before the run's timeout would,
/// so a run that read on past the cancel would end at the end of the output, with the sleeper gone.
@Test(.timeLimit(.minutes(1))) func childCanceledEndsWhileALeftProcessHoldsItsOutput() async throws {
  let tree = try ForkingChild(leavingTheSleeper: true)
  defer { tree.killLeftovers() }
  let arguments = tree.arguments
  let running = Task {
    try await ChildProcess.run("/bin/sh", arguments, environment: [:], timeout: .seconds(50))
  }
  let pids = try await tree.started(within: .seconds(45))
  #expect(await isGone(pids.grandchild, within: .seconds(20)))

  running.cancel()
  await #expect(throws: ChildProcessFailure.canceled) { try await running.value }

  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))
  #expect(await isGone(pids.child, within: .seconds(20)))
}

/// Only the child's own tree is killed: a process this one started beside it keeps running.
@Test(.timeLimit(.minutes(1))) func childTimeoutLeavesOtherProcessesAlone() async throws {
  let bystander = Process()
  bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
  bystander.arguments = ["30"]
  try bystander.run()
  defer { bystander.terminate() }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run("/bin/sleep", ["30"], environment: [:], timeout: .milliseconds(500))
  }

  #expect(!(await isGone(bystander.processIdentifier, within: .seconds(2))))
}

/// More children than the first list of them holds are all found.
@Test(.timeLimit(.minutes(1))) func childCanceledKillsManyChildren() async throws {
  let directory = try TemporaryDirectory()
  let noted = directory.file("sleepers")
  let count = 24
  let starts = (1...count).map { _ in "/bin/sleep 30 & /bin/echo $! >> '\(noted)'" }.joined(separator: "; ")
  let sleepers = {
    let text = (try? String(contentsOfFile: noted, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").compactMap { pid_t($0) }
  }
  defer { for pid in sleepers() where isRunning(pid, as: "/bin/sleep") { _ = kill(pid, SIGKILL) } }
  let running = Task {
    try await ChildProcess.run("/bin/sh", ["-c", "\(starts); wait"], environment: [:], timeout: .seconds(60))
  }
  let deadline = ContinuousClock.now + .seconds(45)
  while sleepers().count < count, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  let pids = sleepers()
  try #require(pids.count == count)

  running.cancel()
  await #expect(throws: ChildProcessFailure.canceled) { try await running.value }

  #expect(await areGone(pids, within: .seconds(20)))
}

/// A walk cut short by its cap kills what it found, and only that.
@Test(.timeLimit(.minutes(1))) func killTreeAtItsCapKillsWhatItFound() async throws {
  let tree = try ForkingChild()
  defer { tree.killLeftovers() }
  let root = Process()
  root.executableURL = URL(fileURLWithPath: "/bin/sh")
  root.arguments = tree.arguments
  try root.run()
  let pids = try await tree.started(within: .seconds(45))

  // One pass lists the root's children: the grandchild, and not the sleeper below it.
  ChildProcess.killTree(from: root.processIdentifier, maximumPasses: 1)

  #expect(await areGone([pids.child, pids.grandchild], within: .seconds(20)))
  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))
}

/// The tree's walk never stops or kills launchd or this process, whatever lists them.
@Test(.timeLimit(.minutes(1))) func killTreeSparesLaunchdAndThisProcess() throws {
  let bystander = Process()
  bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
  bystander.arguments = ["30"]
  try bystander.run()
  defer { bystander.terminate() }

  for spared in [-1, 0, 1, getpid()] { #expect(!ChildProcess.isKillable(spared)) }
  #expect(ChildProcess.isKillable(bystander.processIdentifier))
}

/// A child reaped by another waiter fails the wait. Its grandchild holds the output open until the test has reaped
/// the child, so the run waits for the child only after that.
@Test(.timeLimit(.minutes(1))) func childReapedElsewhereFailsTheWait() async throws {
  let directory = try TemporaryDirectory()
  let noted = directory.file("child")
  let go = directory.file("go")
  defer { FileManager.default.createFile(atPath: go, contents: nil) }
  // For about 60 s at most, so that it ends even if the test does not. Its `$` are escaped from the child, which
  // reads it inside double quotes.
  let holding = "i=0; while [ ! -e '\(go)' ] && [ \\$i -lt 1200 ]; do /bin/sleep 0.05; i=\\$((i + 1)); done"
  let running = Task {
    try await ChildProcess.run(
      "/bin/sh", ["-c", "/bin/echo $$ > '\(noted)'; /bin/sh -c \"\(holding)\" &"], environment: [:],
      timeout: .seconds(60))
  }
  let deadline = ContinuousClock.now + .seconds(45)
  var pid: pid_t?
  while pid == nil, ContinuousClock.now < deadline {
    pid = (try? String(contentsOfFile: noted, encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
    if pid == nil { try await Task.sleep(for: .milliseconds(10)) }
  }
  let child = try #require(pid)
  var status: Int32 = 0
  while waitpid(child, &status, WNOHANG) == 0, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  FileManager.default.createFile(atPath: go, contents: nil)

  await #expect(throws: ChildProcessFailure.cannotRead(ECHILD)) { try await running.value }
}

/// What the leftover cleanups kill: only children of this process.
@Test(.timeLimit(.minutes(1))) func leftoverCheckFindsOnlyChildrenOfThisProcess() throws {
  let child = Process()
  child.executableURL = URL(fileURLWithPath: "/bin/sleep")
  child.arguments = ["30"]
  try child.run()
  defer { child.terminate() }

  #expect(isChildOfThisProcess(child.processIdentifier))
  #expect(!isChildOfThisProcess(getpid()))
  #expect(!isChildOfThisProcess(1))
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

/// Whether every one of `pids` is gone, polled for at most `limit` in all.
func areGone(_ pids: [pid_t], within limit: Duration) async -> Bool {
  let deadline = ContinuousClock.now + limit
  for pid in pids where !(await isGone(pid, within: deadline - .now)) { return false }
  return true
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

/// Kills the child whose pid `pidFile` holds if a test left it running, whatever became of the test.
func killLeftover(pidFile: String) {
  if let pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap({ pid_t($0.dropLast()) }),
    isChildOfThisProcess(pid)
  {
    _ = kill(pid, SIGKILL)
  }
}

/// Whether `pid` is a child of this process, as a child a test had `ChildProcess` start is, so that the test may
/// kill it. Not its path: `/bin/sh` runs as the shell it selects, such as `/bin/bash`.
func isChildOfThisProcess(_ pid: pid_t) -> Bool {
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
  return pid_t(info.pbi_ppid) == getpid()
}

/// Whether `pid` is a `program` that a test started and may kill: a pid is checked before it is killed, since once
/// reaped it may be another process's.
func isRunning(_ pid: pid_t, as program: String) -> Bool {
  var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
  let length = proc_pidpath(pid, &path, UInt32(path.count))
  guard length > 0 else { return false }
  return String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) == program
}

/// A shell to run as a child, with what it starts, in a temporary directory. It notes its pid and starts a
/// grandchild shell, which notes its own and starts a sleeper, which sleeps for 30 s; the grandchild notes the
/// sleeper's pid. All three hold the child's output open. By default the child waits for the grandchild, and the
/// grandchild waits for the sleeper and then writes `finished`. One `leavingTheSleeper` has the grandchild exit at
/// once, so that the sleeper's parent is gone, while the child sleeps with its output closed; that sleeper sleeps
/// for 40 s.
private final class ForkingChild {
  let directory: TemporaryDirectory
  let arguments: [String]

  init(leavingTheSleeper: Bool = false) throws {
    directory = try TemporaryDirectory()
    let grandchild = directory.file("grandchild.sh")
    let script = """
      /bin/echo $$ > '\(directory.file("grandchild"))'
      /bin/sleep \(leavingTheSleeper ? 40 : 30) &
      /bin/echo $! > '\(directory.file("sleeper"))'
      \(leavingTheSleeper ? "exit 0" : "wait")
      /bin/echo done > '\(directory.file("finished"))'

      """
    try Data(script.utf8).write(to: URL(fileURLWithPath: grandchild))
    let noted = "/bin/echo $$ > '\(directory.file("child"))'"
    arguments = [
      "-c",
      leavingTheSleeper
        ? "\(noted); /bin/sh '\(grandchild)'; /bin/sleep 30 >/dev/null 2>&1"
        : "\(noted); /bin/sh '\(grandchild)' & wait",
    ]
  }

  var finished: String { directory.file("finished") }

  /// The three pids, once all are noted.
  var pids: (child: pid_t, grandchild: pid_t, sleeper: pid_t)? {
    guard let child = pid(in: "child"), let grandchild = pid(in: "grandchild"),
      let sleeper = pid(in: "sleeper")
    else { return nil }
    return (child, grandchild, sleeper)
  }

  /// The three pids, waiting for them to be noted.
  func started(within limit: Duration) async throws -> (child: pid_t, grandchild: pid_t, sleeper: pid_t) {
    let deadline = ContinuousClock.now + limit
    while pids == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    return try #require(pids)
  }

  /// Kills the sleeper if a test left it running, whatever became of the test: the shells above it then end on
  /// their own.
  func killLeftovers() {
    if let sleeper = pid(in: "sleeper"), isRunning(sleeper, as: "/bin/sleep") { _ = kill(sleeper, SIGKILL) }
  }

  private func pid(in name: String) -> pid_t? {
    (try? String(contentsOfFile: directory.file(name), encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
  }
}
