import CerebryteTerminal
import CerebryteTestSupport
import Foundation
import Synchronization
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
  // Group 0: a group of the child's own, whose id is its pid, so that stopping it stops nothing of this process's.
  #expect(read.group == 0)
}

/// The child leads a process group of its own, not this process's.
@Test(.timeLimit(.minutes(1))) func childLeadsAGroupOfItsOwn() async throws {
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "/bin/echo $$; exec /bin/ps -o pgid= -p $$"], environment: [:], timeout: .seconds(10))

  let numbers = String(decoding: ran.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap {
    pid_t($0)
  }
  try #require(ran.status == 0 && numbers.count == 2)
  #expect(numbers[1] == numbers[0])
  #expect(numbers[1] != getpgrp())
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

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sh", ["-c", sleeping], environment: [:], timeout: .seconds(2),
      reading: heldUntil {
        (try? String(contentsOfFile: noted, encoding: .utf8)).flatMap { pid_t($0.dropLast()) } != nil
      })
  }

  let pid = try #require(
    (try? String(contentsOfFile: noted, encoding: .utf8)).flatMap { pid_t($0.dropLast()) })
  #expect(await isGone(pid, within: .seconds(30)))
  #expect(await neverAppears(finished, for: .seconds(2)))
}

@Test(.timeLimit(.minutes(1))) func childTimeoutKillsWhatItStarted() async throws {
  let tree = try ForkingChild()
  defer { tree.killLeftovers() }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sh", tree.arguments, environment: [:], timeout: .seconds(5), reading: heldUntil(tree.hasStarted))
  }

  let pids = try #require(tree.pids)
  #expect(await areGone([pids.child, pids.grandchild, pids.sleeper], within: .seconds(20)))
  #expect(await neverAppears(tree.finished, for: .seconds(2)))
}

/// The grandchild and its sleeper hold the child's output open, and the cancel kills them too: none of the three is
/// left, and `finished`, which the grandchild writes once its sleeper ends on its own, is never written. Neither
/// check is bounded by elapsed time, which a test task resumed late stretches.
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

/// A sleeper whose parent exited is no longer the child's descendant, but it is still in the child's process group,
/// so killing the child's group kills it too. It sleeps long enough that a test resumed late on a stalled runner
/// still finds it running until the kill.
@Test(.timeLimit(.minutes(1))) func childCanceledKillsALeftProcessInItsGroup() async throws {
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

  #expect(await areGone([pids.child, pids.sleeper], within: .seconds(20)))
}

/// A sleeper in a group of its own whose parent exited has left both the child's tree and its group, so it is not
/// found, and it still holds the child's output open. The run ends at the cancel all the same, without waiting for
/// the end of that output: the sleeper is still running once it has. It sleeps past the test's limit, so a run
/// that read on past the cancel would fail the test, and the run's timeout is longer still.
@Test(.timeLimit(.minutes(1))) func childCanceledEndsWhileALeftProcessHoldsItsOutput() async throws {
  let tree = try ForkingChild(leavingTheSleeper: true, sleeperInAGroupOfItsOwn: true)
  defer { tree.killLeftovers() }
  let arguments = tree.arguments
  let running = Task {
    try await ChildProcess.run("/bin/sh", arguments, environment: [:], timeout: .seconds(300))
  }
  let pids = try await tree.started(within: .seconds(45))
  #expect(await isGone(pids.grandchild, within: .seconds(20)))
  try #require(getpgid(pids.sleeper) == pids.sleeper)

  running.cancel()
  await #expect(throws: ChildProcessFailure.canceled) { try await running.value }

  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))
  #expect(await isGone(pids.child, within: .seconds(20)))
}

/// A run ends at its timeout too while such a sleeper holds the child's output open. The sleeper sleeps past the
/// test's limit, so a run that waited for the end of that output would fail the test.
@Test(.timeLimit(.minutes(1))) func childTimeoutEndsWhileALeftProcessHoldsItsOutput() async throws {
  let tree = try ForkingChild(leavingTheSleeper: true, sleeperInAGroupOfItsOwn: true)
  defer { tree.killLeftovers() }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sh", tree.arguments, environment: [:], timeout: .seconds(5), reading: heldUntil(tree.hasStarted))
  }

  let pids = try await tree.started(within: .seconds(45))
  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))
  #expect(await isGone(pids.child, within: .seconds(20)))
}

/// A detached process that keeps the child's group, started by a double fork, is killed with the group, and so is
/// the process below it: neither is below the child once the middle process has exited. Both ignore SIGHUP, as a
/// detached process would, so that only the kill ends them, and sleep long enough that a test resumed late on a
/// stalled runner still finds them running until it.
@Test(.timeLimit(.minutes(1))) func childCanceledKillsADoubleForkedProcessInItsGroup() async throws {
  let directory = try TemporaryDirectory()
  let detached = directory.file("detached.sh")
  let script = """
    trap '' HUP
    /bin/sleep 120 &
    /bin/echo $! > '\(directory.file("sleeper"))'
    /bin/echo $$ > '\(directory.file("detached"))'
    wait

    """
  try Data(script.utf8).write(to: URL(fileURLWithPath: detached))
  let noted = { (name: String) in pid(notedIn: directory.file(name)) }
  defer {
    if let sleeper = NotedProcess.noted(in: directory.file("sleeper")).first, let leader = noted("child"),
      getpgid(sleeper.pid) == leader, isRunning(sleeper.pid, as: "/bin/sleep")
    {
      sleeper.killIfStillIt()
    }
  }
  let child = "/bin/echo $$ > '\(directory.file("child"))'; ( /bin/sh '\(detached)' & ); exec /bin/sleep 120"
  let running = Task {
    try await ChildProcess.run("/bin/sh", ["-c", child], environment: [:], timeout: .seconds(50))
  }
  let deadline = ContinuousClock.now + .seconds(45)
  while [noted("child"), noted("detached"), noted("sleeper")].contains(nil), ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  let leader = try #require(noted("child"))
  let pids = try [#require(noted("detached")), #require(noted("sleeper"))]
  try #require(pids.allSatisfy { getpgid($0) == leader && !isChild(of: leader, $0) })

  running.cancel()
  await #expect(throws: ChildProcessFailure.canceled) { try await running.value }

  #expect(await areGone(pids, within: .seconds(20)))
}

/// A chain of processes, each starting the next and exiting at once, has a fork under way at almost any instant,
/// and none of it is below the child once its second link has started: it is killed only once it is 20 links long.
/// The group's kills leave none of it running. Each link ignores SIGHUP, which the system sends a group orphaned
/// while stopped, so that only a kill ends it; and the chain ends itself once `stop` exists, or after a few tens of
/// thousands of links, so that a chain that escaped would not run on past the test.
@Test(.timeLimit(.minutes(1))) func childCanceledKillsAChainForkingAsItIsKilled() async throws {
  let directory = try TemporaryDirectory()
  let link = directory.file("link.sh")
  let stop = directory.file("stop")
  let started = directory.file("started")
  let script = """
    trap '' HUP
    [ -e '\(stop)' ] && exit 0
    [ "$1" -gt 0 ] || exit 0
    [ "$1" -le 29980 ] && : > '\(started)'
    /bin/sh '\(link)' $(($1 - 1)) &

    """
  try Data(script.utf8).write(to: URL(fileURLWithPath: link))
  defer { FileManager.default.createFile(atPath: stop, contents: nil) }
  let noted = directory.file("child")
  let child = "/bin/echo $$ > '\(noted)'; /bin/sh '\(link)' 30000 & exec /bin/sleep 120"
  let running = Task {
    try await ChildProcess.run("/bin/sh", ["-c", child], environment: [:], timeout: .seconds(50))
  }
  let deadline = ContinuousClock.now + .seconds(45)
  while !FileManager.default.fileExists(atPath: started), ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  let leader = try #require(pid(notedIn: noted))
  try #require(FileManager.default.fileExists(atPath: started))

  running.cancel()
  await #expect(throws: ChildProcessFailure.canceled) { try await running.value }

  // Its members are no children of this process: launchd reaps them once they are killed.
  let emptied = ContinuousClock.now + .seconds(20)
  while !groupMembers(leader).isEmpty, ContinuousClock.now < emptied {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(groupMembers(leader).isEmpty)
}

/// A child that exits with its answer is not held up by a process it left that holds its output open: the read ends
/// soon after the exit, with what the child printed. The process is in a group of its own, so nothing kills it, and
/// it sleeps for 120 s. The run's timeout is longer than the test's limit, so a run that waited for either the end of
/// the output or the deadline would fail the test.
@Test(.timeLimit(.minutes(1))) func childThatExitsIsNotHeldUpByAProcessHoldingItsOutput() async throws {
  let token = "fake-\(UUID().uuidString)"
  let tree = try ForkingChild(
    leavingTheSleeper: true, sleeperInAGroupOfItsOwn: true, thenPrinting: token)
  defer { tree.killLeftovers() }

  let ran = try await ChildProcess.run("/bin/sh", tree.arguments, environment: [:], timeout: .seconds(300))

  #expect(ran.status == 0)
  #expect(ran.stdout == Data(token.utf8))
  #expect(ran.outputHeld)
  let pids = try await tree.started(within: .seconds(45))
  #expect(getpgid(pids.sleeper) == pids.sleeper)
  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))
}

/// What a child that exits on its own leaves in its group runs on, and the child's answer is kept: here a sleeper
/// whose parent exited, which holds the output open for 120 s. The child is left unreaped, so that its group's id
/// can be no other's, and a lookup meanwhile does not let go of a group that still has a member. The client's
/// ending kills the sleeper and reaps the child. The run's timeout is longer than the test's limit, so a run that
/// waited for the end of the output would fail the test.
@Test(.timeLimit(.minutes(1))) func childThatExitsLeavesWhatItLeftRunningUntilTheEnding() async throws {
  let groups = ChildGroups()
  defer { groups.killAll() }
  let token = "fake-\(UUID().uuidString)"
  let tree = try ForkingChild(leavingTheSleeper: true, thenPrinting: token)
  defer { tree.killLeftovers() }

  let ran = try await ChildProcess.run(
    "/bin/sh", tree.arguments, environment: [:], timeout: .seconds(300), groups: groups)

  #expect(ran.status == 0)
  #expect(ran.stdout == Data(token.utf8))
  let pids = try await tree.started(within: .seconds(45))
  #expect(getpgid(pids.sleeper) == pids.child && isRunning(pids.sleeper, as: "/bin/sleep"))
  #expect(isUnreaped(pids.child))
  let lookup = try #require(groups.reserve())
  groups.release(lookup)
  #expect(isUnreaped(pids.child))
  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))

  groups.killAll()

  #expect(await isGone(pids.sleeper, within: .seconds(20)))
  #expect(!isUnreaped(pids.child))
}

/// A child that exits on its own has its group neither signaled nor let go when its run is over: the child stays
/// unreaped, its group held. The client's ending kills the group, in the two rounds that find nothing left in it,
/// and reaps the child.
@Test(.timeLimit(.minutes(1))) func childThatExitsIsKeptUnreapedForTheEnding() async throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)

  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "/bin/echo $$"], environment: [:], timeout: .seconds(50), groups: groups)

  let child = try #require(pid_t(String(decoding: ran.stdout.dropLast(), as: UTF8.self)))
  #expect(recorder.sent.isEmpty)
  #expect(isUnreaped(child))
  groups.killAll()
  #expect(recorder.sent == endingKills(of: [child]))
  #expect(!isUnreaped(child))
}

/// A parked group is let go, and its leader reaped, at the first lookup after nothing is left in it: while its
/// sleeper runs a lookup keeps it, and once the test has killed the sleeper, the next lets it go, and every slot is
/// free again. The sleeper's output goes elsewhere, so the run ends as the child exits.
@Test(.timeLimit(.minutes(1))) func exitedChildsGroupIsLetGoOnceNothingIsLeftInIt() async throws {
  let groups = ChildGroups()
  defer { groups.killAll() }
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "/bin/echo $$; /bin/sleep 120 >/dev/null 2>&1 & /bin/echo $!"], environment: [:],
    timeout: .seconds(50), groups: groups)
  let pids = String(decoding: ran.stdout, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
  try #require(pids.count == 2)
  let (child, sleeper) = (pids[0], pids[1])
  try await waitUntilRunning(sleeper, as: "/bin/sleep", within: .seconds(45))
  let noted = try #require(NotedProcess(sleeper))
  defer { if getpgid(sleeper) == child, isRunning(sleeper, as: "/bin/sleep") { noted.killIfStillIt() } }
  try #require(getpgid(sleeper) == child)

  let kept = try #require(groups.reserve())
  groups.release(kept)
  #expect(isUnreaped(child))
  noted.killIfStillIt()
  try #require(await isGone(sleeper, within: .seconds(20)))
  let lettingGo = try #require(groups.reserve())
  groups.release(lettingGo)

  #expect(!isUnreaped(child))
  #expect((0..<ChildGroups.capacity).allSatisfy { _ in groups.reserve() != nil })
}

/// A child that prints an answer but does not exit by the deadline is killed, and its answer is never given.
@Test(.timeLimit(.minutes(1))) func childThatPrintsButDoesNotExitTimesOut() async throws {
  let directory = try TemporaryDirectory()
  let noted = directory.file("child")
  defer { killLeftover(pidFile: noted) }
  let child = "/bin/echo $$ > '\(noted)'; /usr/bin/printf fake-token; exec /bin/sleep 120"

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sh", ["-c", child], environment: [:], timeout: .seconds(2),
      reading: heldUntil { pid(notedIn: noted).map { isRunning($0, as: "/bin/sleep") } ?? false })
  }

  let printing = try #require(pid(notedIn: noted))
  #expect(await isGone(printing, within: .seconds(20)))
}

/// A child that is only stopped has not exited, though the system's wait for exits reports it, so its run goes on
/// to its deadline and kills it, rather than give the stop as its answer, 128 plus the signal. Here the first look
/// for the exit is held until the test has stopped the child: with `SIGSTOP`, or with `SIGTTIN`, as reading the
/// terminal from outside its foreground group would.
@Test(.timeLimit(.minutes(1)), arguments: [SIGSTOP, SIGTTIN])
func stoppedChildIsNotTakenForOneThatExited(signal: Int32) async throws {
  let first = Atomic(true)
  let stopped = Mutex<pid_t?>(nil)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    guard first.exchange(false, ordering: .relaxed) else { return }
    stopped.withLock { $0 = pid }
    _ = kill(pid, signal)
    let deadline = ContinuousClock.now + .seconds(45)
    while !isStopped(pid), ContinuousClock.now < deadline { usleep(1_000) }
  }
  let groups = ChildGroups()
  defer { groups.killAll() }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sleep", ["30"], environment: [:], timeout: .seconds(2), groups: groups, reading: reading)
  }

  let pid = try #require(stopped.withLock { $0 })
  #expect(await isGone(pid, within: .seconds(30)))
}

/// A child its run kills is waited for until it has exited, not only stopped, as the kill stops it first: here the
/// kill's `SIGKILL` reaches the child a second after its `SIGSTOP`, so a run that took the stop for the exit would
/// end with the child still stopped. Only the child itself is signaled. The exit wait's limit is 30 s, past the
/// sleeper's own end, as the delayed `SIGKILL` goes by a queue a starved runner can hold up past the standard 5 s:
/// the run would then give up on the child, and return before it has exited.
@Test(.timeLimit(.minutes(1))) func killedChildIsWaitedForPastItsStop() async throws {
  let signals = ProcessSignals(
    process: { pid, signal in
      guard signal == SIGKILL else {
        _ = kill(pid, signal)
        return
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1)) { _ = kill(pid, SIGKILL) }
    },
    group: { _, _ in false },
    members: { _ in 0 })
  let groups = ChildGroups(signals: signals, exitWaitLimit: .seconds(30))
  defer { groups.killAll() }
  let child = Mutex<pid_t?>(nil)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    child.withLock { $0 = pid }
  }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sleep", ["30"], environment: [:], timeout: .milliseconds(200), groups: groups, reading: reading)
  }

  let pid = try #require(child.withLock { $0 })
  #expect(hasExited(pid))
}

/// A child seen to exit only once the deadline has passed, as after a stall, exited on its own and gives its answer:
/// the run looks at the exit before the deadline. The first look is held until the child has exited and the deadline
/// has passed: the deadline is the timeout after the run began, which is before that look.
@Test(.timeLimit(.minutes(1))) func childSeenToExitOnlyPastTheDeadlineGivesItsAnswer() async throws {
  let timeout = Duration.seconds(1)
  let first = Atomic(true)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    guard first.exchange(false, ordering: .relaxed) else { return }
    let began = ContinuousClock.now
    _ = waitUntilExited(pid)
    while ContinuousClock.now < began + timeout + .milliseconds(200) { usleep(10_000) }
  }

  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "/usr/bin/printf fake-token"], environment: [:], timeout: timeout, reading: reading)

  #expect(ran.status == 0)
  #expect(ran.stdout == Data("fake-token".utf8))
}

/// What the child printed is read before the grace after its exit is looked at, however late the read comes to it.
/// Here the grace is none, and the exit is seen before anything is read, as when a stalled run resumes past it. So
/// is it when the output is still open then, as here when the child leaves a process holding it. Only then is it
/// sure to be said held: without one it may be or not, as a child being spawned by another test holds a copy of
/// this one's output until it execs.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func childOutputIsReadThoughTheGraceHasPassed(leftHeld: Bool) async throws {
  let tree =
    try leftHeld
    ? ForkingChild(leavingTheSleeper: true, thenPrinting: "fake-token") : nil
  defer { tree?.killLeftovers() }
  let first = Atomic(true)
  let reading = ChildReading(exitGrace: .zero) { pid in
    if first.exchange(false, ordering: .relaxed) { _ = waitUntilExited(pid) }
  }

  let ran = try await ChildProcess.run(
    "/bin/sh", tree?.arguments ?? ["-c", "/usr/bin/printf fake-token"], environment: [:],
    timeout: .seconds(50), reading: reading)

  #expect(ran.status == 0)
  #expect(ran.stdout == Data("fake-token".utf8))
  if leftHeld { #expect(ran.outputHeld) }
}

/// A child reaped elsewhere before the run sees it exit fails the wait, and its group, whose id may be another's by
/// then, is never signaled, not even by the client's ending. The first look for the exit is held until the test
/// has reaped the child.
@Test(.timeLimit(.minutes(1))) func childReapedBeforeItIsSeenToExitIsNeverSignaled() async throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let first = Atomic(true)
  let reaped = Atomic(false)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    guard first.exchange(false, ordering: .relaxed), waitUntilExited(pid) else { return }
    var status: Int32 = 0
    reaped.store(waitpid(pid, &status, 0) == pid, ordering: .relaxed)
  }

  await #expect(throws: ChildProcessFailure.cannotRead(ECHILD)) {
    try await ChildProcess.run(
      "/bin/sh", ["-c", "exit 0"], environment: [:], timeout: .seconds(50), groups: groups, reading: reading)
  }

  let reapedHere = reaped.load(ordering: .relaxed)
  #expect(reapedHere)
  groups.killAll()
  #expect(recorder.sent.isEmpty)
}

/// Only the child's own tree is killed: a process this one started beside it keeps running. It sleeps past the
/// test's limit, so that a test resumed late on a loaded runner still finds it running unless it was killed.
@Test(.timeLimit(.minutes(1))) func childTimeoutLeavesOtherProcessesAlone() async throws {
  let bystander = Process()
  bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
  bystander.arguments = ["120"]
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
  let starts = (1...count).map { _ in "/bin/sleep 120 & /bin/echo $! >> '\(noted)'" }.joined(separator: "; ")
  let sleepers = {
    let text = (try? String(contentsOfFile: noted, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").compactMap { pid_t($0) }
  }
  defer {
    for sleeper in NotedProcess.noted(in: noted) where isRunning(sleeper.pid, as: "/bin/sleep") {
      sleeper.killIfStillIt()
    }
  }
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

/// A walk cut short by its cap kills what it found, and only that. The sleeper is in a group of its own, so only the
/// walk could reach it. The root, which `Process` starts in a group of its own, leads its group as a child does. The
/// sleeper sleeps long enough that a test resumed late on a stalled runner still finds it running.
@Test(.timeLimit(.minutes(1))) func killTreeAtItsCapKillsWhatItFound() async throws {
  let tree = try ForkingChild(sleeperInAGroupOfItsOwn: true)
  defer { tree.killLeftovers() }
  let root = Process()
  root.executableURL = URL(fileURLWithPath: "/bin/sh")
  root.arguments = tree.arguments
  try root.run()
  let pids = try await tree.started(within: .seconds(45))
  try #require(getpgid(root.processIdentifier) == root.processIdentifier)
  try #require(getpgid(pids.sleeper) == pids.sleeper)

  // One pass lists the root's children: the grandchild, and not the sleeper below it.
  ChildProcess.killTree(from: root.processIdentifier, maximumPasses: 1)

  #expect(await areGone([pids.child, pids.grandchild], within: .seconds(20)))
  #expect(isRunning(pids.sleeper, as: "/bin/sleep"))
}

/// The kill stops the root's group before anything else, kills what it found below the root children first, and
/// kills the group and then the root last, so that the group is not orphaned, and its stopped members continued,
/// before they are killed. A pid the walk finds besides the tree's, as of a command still exiting, changes none of
/// that.
@Test(.timeLimit(.minutes(1))) func killTreeStopsTheGroupFirstAndKillsTheRootLast() async throws {
  // Long, so that a test resumed late on a stalled runner still finds the sleeper running.
  let tree = try ForkingChild()
  defer { tree.killLeftovers() }
  let root = Process()
  root.executableURL = URL(fileURLWithPath: "/bin/sh")
  root.arguments = tree.arguments
  try root.run()
  let pids = try await tree.started(within: .seconds(45))
  let leader = root.processIdentifier
  try #require(getpgid(leader) == leader && getpgid(pids.sleeper) == leader)
  let recorder = SignalRecorder(forwarding: true)

  ChildProcess.killTree(from: leader, signals: recorder.signals)

  let sent = recorder.sent
  #expect(sent.first == .group(leader, SIGSTOP))
  #expect(sent.suffix(2) == [.group(leader, SIGKILL), .process(leader, SIGKILL)])
  let stops = sent.indices.filter { sent[$0].number == SIGSTOP }
  let kills = sent.indices.filter { sent[$0].number == SIGKILL }
  #expect(stops.allSatisfy { stop in kills.allSatisfy { stop < $0 } })
  #expect(sent.contains(.process(pids.sleeper, SIGSTOP)) && sent.contains(.process(pids.grandchild, SIGSTOP)))
  let sleeperKilled = try #require(sent.firstIndex(of: .process(pids.sleeper, SIGKILL)))
  let grandchildKilled = try #require(sent.firstIndex(of: .process(pids.grandchild, SIGKILL)))
  #expect(sleeperKilled < grandchildKilled)
  #expect(await areGone([pids.grandchild, pids.sleeper], within: .seconds(20)))
}

/// A process that joins the root's group just after the group is killed, as one whose fork was under way as the
/// kill went through the group does, is killed too: the group is killed again until its kill reaches no process.
/// Nothing else signals it before the test reaps it, so its SIGKILL is the tree's. Both are children of this
/// process, so the test reaps them, whatever its outcome.
@Test(.timeLimit(.minutes(1))) func killTreeKillsWhatJoinsTheGroupAsItIsKilled() throws {
  let root = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(root) }
  let joined = Mutex<pid_t?>(nil)
  defer { if let joiner = joined.withLock({ $0 }) { killAndReap(joiner) } }
  let signals = ProcessSignals(
    process: { _ = kill($0, $1) },
    group: { group, signal in
      let reached = killpg(group, signal) == 0
      if signal == SIGKILL {
        joined.withLock { joiner in
          if joiner == nil { joiner = try? spawnChild(["/bin/sleep", "120"], inGroup: group) }
        }
      }
      return reached
    })

  ChildProcess.killTree(from: root, signals: signals)

  let joiner = try #require(joined.withLock { $0 })
  var status: Int32 = 0
  let deadline = ContinuousClock.now + .seconds(20)
  while waitpid(joiner, &status, WNOHANG) == 0, ContinuousClock.now < deadline { usleep(1_000) }
  #expect(status & 0x7F == SIGKILL)
}

/// A kill whose thread waits past the limit, just after a process joined the group, as on a busy Mac, still kills
/// that process: the group is killed once more after the limit. Nothing else signals it before the test reaps it,
/// so its SIGKILL is the tree's. Both are children of this process, so the test reaps them, whatever its outcome.
@Test(.timeLimit(.minutes(1))) func killTreeHeldUpPastItsLimitKillsWhatJoinedTheGroup() throws {
  let limit = Duration.milliseconds(20)
  let root = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(root) }
  let joined = Mutex<pid_t?>(nil)
  defer { if let joiner = joined.withLock({ $0 }) { killAndReap(joiner) } }
  let signals = ProcessSignals(
    process: { _ = kill($0, $1) },
    group: { group, signal in
      let reached = killpg(group, signal) == 0
      if signal == SIGKILL {
        let joining = joined.withLock { joiner in
          guard joiner == nil else { return false }
          joiner = try? spawnChild(["/bin/sleep", "120"], inGroup: group)
          return true
        }
        let heldUntil = ContinuousClock.now + limit + .milliseconds(50)
        while joining, ContinuousClock.now < heldUntil { usleep(5_000) }
      }
      return reached
    })

  ChildProcess.killTree(from: root, signals: signals, groupKillLimit: limit)

  let joiner = try #require(joined.withLock { $0 })
  var status: Int32 = 0
  let deadline = ContinuousClock.now + .seconds(20)
  while waitpid(joiner, &status, WNOHANG) == 0, ContinuousClock.now < deadline { usleep(1_000) }
  #expect(status & 0x7F == SIGKILL)
}

/// A kill that leaves processes in the group gives how many, once it has repeated the group's kill for as long as
/// it may: here none of its signals is sent, and the group's kill reaches nothing, as for processes that cannot be
/// signaled, while the root and a process that joined its group run on. Both are children of this process, so the
/// test kills and reaps them, whatever its outcome.
@Test(.timeLimit(.minutes(1))) func killTreeCountsWhatItLeftRunningInTheGroup() throws {
  let root = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(root) }
  let joiner = try spawnChild(["/bin/sleep", "120"], inGroup: root)
  defer { killAndReap(joiner) }
  try #require(groupMembers(root).sorted() == [root, joiner].sorted())

  let left = ChildProcess.killTree(
    from: root, signals: ProcessSignals(process: { _, _ in }, group: { _, _ in false }),
    groupKillLimit: .milliseconds(20))

  #expect(left == 2)
}

/// The kill ends once its limit has passed even while every kill reaches a process, as when one is started again
/// each time, and its last kill comes after the limit. Here none of its signals is sent, so the root and a process
/// that joined its group run on, and it gives 2. Both are children of this process, so the test kills and reaps
/// them, whatever its outcome.
@Test(.timeLimit(.minutes(1))) func killTreeEndsAtItsLimitWithAKillSentAfterIt() throws {
  let root = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(root) }
  let joiner = try spawnChild(["/bin/sleep", "120"], inGroup: root)
  defer { killAndReap(joiner) }
  let kills = Mutex<[ContinuousClock.Instant]>([])
  let signals = ProcessSignals(
    process: { _, _ in },
    group: { _, signal in
      if signal == SIGKILL { kills.withLock { $0.append(.now) } }
      return true
    })
  let limit = Duration.milliseconds(50)
  let began = ContinuousClock.now

  let left = ChildProcess.killTree(from: root, signals: signals, groupKillLimit: limit)

  #expect(ContinuousClock.now - began >= limit)
  let lastKill = try #require(kills.withLock { $0.last })
  #expect(lastKill >= began + limit)
  #expect(left == 2)
}

/// A run's kill of its child's group pauses between rounds as the client's ending does, a millisecond at least,
/// rather than going round again at once, so that its kills leave the CPU to the processes they killed: here every
/// kill is taken to reach a process, for a limit of 50 ms, so the kill can go round no more than about 50 times.
@Test(.timeLimit(.minutes(1))) func runsKillPausesBetweenItsRounds() {
  let kills = KillCount()

  let left = ChildProcess.killedUntilEmpty(
    leaders[0], signals: reachingEveryTime(kills), limit: .milliseconds(50))

  #expect(left == 1)
  #expect(kills.count.load(ordering: .relaxed) <= 52)
}

/// A run's kill backs off as the client's ending does, for 10 ms, once its kills reach nothing while members are
/// left: here the count finds two members in a group no kill reaches, for a limit of 50 ms, so after its first few
/// rounds, a millisecond apart, the kill goes round no more than about 5 times.
@Test(.timeLimit(.minutes(1))) func runsKillBacksOffFromAGroupItCannotKill() {
  let kills = KillCount()
  let signals = ProcessSignals(
    process: { _, _ in },
    group: { _, _ in
      kills.count.add(1, ordering: .relaxed)
      return false
    },
    members: { _ in 2 })

  let left = ChildProcess.killedUntilEmpty(leaders[0], signals: signals, limit: .milliseconds(50))

  #expect(left == 2)
  #expect(kills.count.load(ordering: .relaxed) <= 10)
}

/// Processes that join the group after a round in which the kill reached nothing and none was left, as a fork's
/// does when it lands between the kill's listing of the group and its signaling of the forking parent, are killed
/// too: the kill ends only after two such rounds in a row, and counts them again from none once a kill reaches a
/// process. Here one joins as the round after each of the first two such rounds begins. Nothing else signals them
/// before the test reaps them, so their SIGKILL is the tree's. All are children of this process, so the test reaps
/// them, whatever its outcome.
@Test(.timeLimit(.minutes(1))) func killTreeKillsWhatJoinsTheGroupAfterAQuietRound() throws {
  let root = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(root) }
  struct Joining {
    var afterQuiet = false
    var joiners: [pid_t] = []
  }
  let joining = Mutex(Joining())
  defer { for joiner in joining.withLock({ $0.joiners }) { killAndReap(joiner) } }
  let signals = ProcessSignals(
    process: { _ = kill($0, $1) },
    group: { group, signal in
      guard signal == SIGKILL else { return killpg(group, signal) == 0 }
      joining.withLock { joining in
        if joining.afterQuiet, joining.joiners.count < 2,
          let joiner = try? spawnChild(["/bin/sleep", "120"], inGroup: group)
        {
          joining.joiners.append(joiner)
        }
      }
      let reached = killpg(group, signal) == 0
      joining.withLock { $0.afterQuiet = !reached }
      return reached
    })

  ChildProcess.killTree(from: root, signals: signals, groupKillLimit: .seconds(30))

  let joiners = joining.withLock { $0.joiners }
  try #require(joiners.count == 2)
  for joiner in joiners {
    var status: Int32 = 0
    let deadline = ContinuousClock.now + .seconds(20)
    while waitpid(joiner, &status, WNOHANG) == 0, ContinuousClock.now < deadline { usleep(1_000) }
    #expect(status & 0x7F == SIGKILL)
  }
}

/// A process of another user, here launchd, is described as one that has not exited, though it may not be
/// signaled: so the kill counts such a member as left, and does so without signaling it, as the test's kills of
/// launchd's group are sent nowhere. Not run where launchd is not described at all, as in a sandbox, or is this
/// user's, as when the tests run as root.
@Test(.timeLimit(.minutes(1)), .enabled(if: launchdIsDescribedAsAnotherUsers()))
func killTreeCountsAMemberOfAnotherUserAsLeft() throws {
  #expect(ChildProcess.hasNotExited(1))
  let left = ChildProcess.killedUntilEmpty(
    1, signals: ProcessSignals(process: { _, _ in }, group: { _, _ in false }), limit: .milliseconds(20))
  #expect(left >= 1)
}

/// Whether launchd's short description can be read, and names another user than this process's.
private func launchdIsDescribedAsAnotherUsers() -> Bool {
  var info = proc_bsdshortinfo()
  let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
  return proc_pidinfo(1, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size && info.pbsi_uid != getuid()
}

/// A round whose kill reaches nothing but whose count finds a member left, as a fork's new process the kill missed,
/// starts the count of quiet rounds again: the kill ends only after two more in a row find nothing. Here the kills
/// are sent nowhere, and the count is scripted.
@Test(.timeLimit(.minutes(1))) func killTreeCountsQuietRoundsAgainAfterOneFindsAMemberLeft() {
  let kills = KillCount()
  let counts = Mutex([0, 1, 0, 0])
  let signals = ProcessSignals(
    process: { _, _ in },
    group: { _, _ in
      kills.count.add(1, ordering: .relaxed)
      return false
    },
    members: { _ in counts.withLock { $0.isEmpty ? 0 : $0.removeFirst() } })

  let left = ChildProcess.killedUntilEmpty(leaders[0], signals: signals, limit: .seconds(30))

  #expect(left == 0)
  #expect(kills.count.load(ordering: .relaxed) == 4)
}

/// A member that kills reach nothing of, but that is counted as left, as another user's process is, is counted only
/// a few rounds back to back: the rounds after are a millisecond apart, until the limit. Here the kills are sent
/// nowhere, and every count finds one member.
@Test(.timeLimit(.minutes(1))) func killTreeSpacesOutItsCountsOfAMemberItCannotReach() {
  let counts = KillCount()
  let signals = ProcessSignals(
    process: { _, _ in }, group: { _, _ in false },
    members: { _ in
      counts.count.add(1, ordering: .relaxed)
      return 1
    })
  let limit = Duration.milliseconds(50)
  let began = ContinuousClock.now

  let left = ChildProcess.killedUntilEmpty(leaders[0], signals: signals, limit: limit)

  #expect(ContinuousClock.now - began >= limit)
  #expect(left == 1)
  // At most a few back to back, then one each millisecond or more.
  #expect(counts.count.load(ordering: .relaxed) <= 4 + 50 + 1)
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

/// A child's group, which `killpg` is given, is never one it reads as another group, launchd's, or this process's
/// own.
@Test(.timeLimit(.minutes(1))) func childGroupIsNeitherOursNorLaunchds() throws {
  let bystander = Process()
  bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
  bystander.arguments = ["30"]
  try bystander.run()
  defer { bystander.terminate() }

  for spared in [-1, 0, 1, getpid(), getpgrp()] { #expect(ChildProcess.group(ledBy: spared) == nil) }
  #expect(ChildProcess.group(ledBy: bystander.processIdentifier) == bystander.processIdentifier)
}

/// No process in this process's group is ever stopped: the system hangs up every process of a group that is
/// orphaned while one of its members is stopped. A tree in this group, which a process the child started could
/// have joined, is only killed, and a process started beside it is neither stopped nor killed. A walk that stopped
/// them would hold them stopped for at least its two quiet passes, which the watcher's tight loop sees. The watcher
/// looks at the three processes the test started, not at the whole group: the system's list of this group's
/// members can name a process that leads a group of its own, such as one another test's kill has stopped. That
/// hides no stop this kill sends: it finds only the root and what is below it, the sleeper, as the root leads no
/// group, and a stop sent to this group as a whole reaches the bystander too.
@Test(.timeLimit(.minutes(1))) func killTreeStopsNothingInThisProcessGroup() async throws {
  let directory = try TemporaryDirectory()
  let noted = directory.file("sleeper")
  let bystander = try spawnInThisGroup(["/bin/sleep", "120"])
  defer { killAndReap(bystander) }
  let root = try spawnInThisGroup(["/bin/sh", "-c", "/bin/sleep 120 & /bin/echo $! > '\(noted)'; wait"])
  defer { killAndReap(root) }
  let deadline = ContinuousClock.now + .seconds(45)
  var noting: pid_t?
  while noting == nil, ContinuousClock.now < deadline {
    noting = (try? String(contentsOfFile: noted, encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
    if noting == nil { try await Task.sleep(for: .milliseconds(10)) }
  }
  let sleeper = try #require(noting)
  let notedSleeper = NotedProcess(sleeper)
  defer { if isRunning(sleeper, as: "/bin/sleep") { notedSleeper?.killIfStillIt() } }
  try #require([bystander, root, sleeper].allSatisfy { getpgid($0) == getpgrp() })
  let watcher = StopWatcher(watching: [bystander, root, sleeper])
  try #require(await watcher.started(within: .seconds(20)))

  ChildProcess.killTree(from: root)

  #expect(watcher.finish().isEmpty)
  #expect(await isGone(sleeper, within: .seconds(20)))
  // Nothing in this group is stopped and the root is killed last, so the shell may end on its own once its sleeper
  // is killed. It must not end any other way, such as hung up.
  var status: Int32 = 0
  #expect(waitpid(root, &status, 0) == root)
  #expect(status & 0x7F == SIGKILL || status & 0x7F == 0, "root ended by signal \(status & 0x7F)")
  #expect(isRunning(bystander, as: "/bin/sleep") && !isStopped(bystander))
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

/// A grace that outlasts a copy of the output held by a child another test is spawning, which keeps it until it
/// execs: under load that spawn has taken over a second, past the standard grace.
private let graceOutlastingSpawnsElsewhere = ChildReading(exitGrace: .seconds(5)) { _ in }

/// A child that leaves nothing running gives its status and what it printed, and the read ends at the end of its
/// output, so it is not said held. The grace outlasts copies held by spawns elsewhere in this process; a process left
/// holding the output stays past it (`childOutputHeldPastTheLongerGraceIsSaidHeld`).
@Test(.timeLimit(.minutes(1))) func childStatusAndOutputAreReported() async throws {
  let ran = try await ChildProcess.run(
    "/bin/sh", ["-c", "printf 'out'; printf 'err' >&2; exit 7"], environment: [:], timeout: .seconds(20),
    reading: graceOutlastingSpawnsElsewhere)

  #expect(ran.status == 7)
  #expect(ran.stdout == Data("out".utf8))
  #expect(!ran.outputHeld)
}

/// The longer grace still says a held output is held: here by a sleeper the child left, in a group of its own, for
/// 120 s.
@Test(.timeLimit(.minutes(1))) func childOutputHeldPastTheLongerGraceIsSaidHeld() async throws {
  let tree = try ForkingChild(
    leavingTheSleeper: true, sleeperInAGroupOfItsOwn: true, thenPrinting: "fake-token")
  defer { tree.killLeftovers() }

  let ran = try await ChildProcess.run(
    "/bin/sh", tree.arguments, environment: [:], timeout: .seconds(50),
    reading: graceOutlastingSpawnsElsewhere)

  #expect(ran.status == 0)
  #expect(ran.stdout == Data("fake-token".utf8))
  #expect(ran.outputHeld)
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

/// What ends the client kills the group of each child running: here in a set of groups of the test's own, so that
/// no other test's child is killed. Its sleeper, which left the child's tree but not its group, goes with it, and the run
/// ends with the child killed. Without that kill the run would time out, as the sleeper sleeps for 120 s: long
/// enough that a test resumed late on a stalled runner still finds it running until the kill.
@Test(.timeLimit(.minutes(1))) func endingKillsARunningChildsGroup() async throws {
  let groups = ChildGroups()
  let tree = try ForkingChild(leavingTheSleeper: true)
  defer { tree.killLeftovers() }
  let arguments = tree.arguments
  let running = Task {
    try await ChildProcess.run("/bin/sh", arguments, environment: [:], timeout: .seconds(50), groups: groups)
  }
  let pids = try await tree.started(within: .seconds(45))
  #expect(await isGone(pids.grandchild, within: .seconds(20)))

  groups.killAll()

  #expect(try await running.value.status == 128 + SIGKILL)
  #expect(await areGone([pids.child, pids.sleeper], within: .seconds(20)))
}

/// A child gives back its slot once its run is over, so every slot can be taken again.
@Test(.timeLimit(.minutes(1))) func childGivesBackItsGroupSlot() async throws {
  let groups = ChildGroups()

  _ = try await ChildProcess.run("/usr/bin/true", [], environment: [:], timeout: .seconds(10), groups: groups)

  #expect((0..<ChildGroups.capacity).allSatisfy { _ in groups.reserve() != nil })
  #expect(groups.reserve() == nil)
}

/// With every slot taken, no child is started, as the client's ending could not kill it.
@Test(.timeLimit(.minutes(1))) func childBeyondTheGroupsHeldCannotStart() async throws {
  let directory = try TemporaryDirectory()
  let started = directory.file("started")
  let groups = ChildGroups()
  for _ in 0..<ChildGroups.capacity { try #require(groups.reserve() != nil) }

  await #expect(throws: ChildProcessFailure.cannotStart(EAGAIN)) {
    try await ChildProcess.run(
      "/bin/sh", ["-c", "/bin/echo > '\(started)'"], environment: [:], timeout: .seconds(10), groups: groups)
  }
  #expect(await neverAppears(started, for: .seconds(1)))
}

/// Groups of no process: the signals sent to them are only recorded, never sent.
private let leaders: [pid_t] = [pid_t.max - 1, pid_t.max - 2]

/// A group forgotten before its leader is reaped is never signaled, and one still held is: in the two rounds that find
/// nothing left in it, as a kill only recorded reaches nothing.
@Test(.timeLimit(.minutes(1))) func endingKillsOnlyTheGroupsStillHeld() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let forgotten = try #require(groups.reserve())
  let held = try #require(groups.reserve())
  groups.hold(leaders[0], in: forgotten)
  groups.hold(leaders[1], in: held)
  groups.forget(forgotten)

  groups.killAll()

  #expect(recorder.sent == endingKills(of: [leaders[1]]))
}

/// Once the client is ending, a child spawned before the ending looked at its slot is killed as its group is held,
/// and no other child is started.
@Test(.timeLimit(.minutes(1))) func endingKillsAGroupHeldAfterIt() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let slot = try #require(groups.reserve())

  groups.killAll()
  #expect(recorder.sent.isEmpty)
  groups.hold(leaders[0], in: slot)

  #expect(recorder.sent == endingKills(of: [leaders[0]]))
  #expect(groups.reserve() == nil)
}

/// The ending repeats the kill of a group while it reaches a process, as one being started as its group was killed
/// is reached only by a later one, and stops once two in a row reach none and find nothing left. The leader is not
/// reaped meanwhile, so that the group's id stays its own.
@Test(.timeLimit(.minutes(1))) func endingRepeatsTheKillWhileItReachesAProcess() throws {
  let leader = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(leader) }
  try #require(waitUntilExited(leader))
  let unreapedAtEachKill = Mutex<[Bool]>([])
  // A limit a stalled runner does not reach between two rounds, so that the ending stops only as a kill reaches
  // nothing.
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in
        unreapedAtEachKill.withLock {
          $0.append(isUnreaped(leader))
          return $0.count < 3
        }
      }), endingKillLimit: .seconds(50))
  let slot = try #require(groups.reserve())
  groups.hold(leader, in: slot)
  try #require(groups.park(slot))

  groups.killAll()

  #expect(unreapedAtEachKill.withLock { $0 } == [true, true, true, true])
  #expect(!isUnreaped(leader))
}

/// A process that joins a group the ending holds just after a kill of it reached nothing, as a fork's does when it
/// lands between the kill's listing of the group and its signaling of the forking parent, is killed too: the ending
/// counts what is left in the group and ends only after two rounds in a row find nothing. Nothing else signals the
/// joiner before the test reaps it, so its SIGKILL is the ending's. Both are children of this process, so the test
/// reaps them, whatever its outcome. The limit is far longer than the killed leader takes to exit on a busy Mac,
/// so that the kills reach nothing before it passes.
@Test(.timeLimit(.minutes(1))) func endingKillsWhatJoinsAGroupAfterAKillReachedNothing() throws {
  let leader = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(leader) }
  let joined = Mutex<pid_t?>(nil)
  defer { if let joiner = joined.withLock({ $0 }) { killAndReap(joiner) } }
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _ = kill($0, $1) },
      group: { group, signal in
        let reached = killpg(group, signal) == 0
        if !reached {
          joined.withLock { joiner in
            if joiner == nil { joiner = try? spawnChild(["/bin/sleep", "120"], inGroup: group) }
          }
        }
        return reached
      }),
    endingKillLimit: .seconds(30))
  let slot = try #require(groups.reserve())
  groups.hold(leader, in: slot)

  groups.killAll()

  let joiner = try #require(joined.withLock { $0 })
  var status: Int32 = 0
  let deadline = ContinuousClock.now + .seconds(20)
  while waitpid(joiner, &status, WNOHANG) == 0, ContinuousClock.now < deadline { usleep(1_000) }
  #expect(status & 0x7F == SIGKILL)
}

/// A group that every kill still reaches, as one with a process that cannot end, is killed until the first round
/// at or past the limit, and at least twice: here by a clock that moves only as the ending pauses, `step` each time.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(Duration.milliseconds(70), 4), (.milliseconds(100), 3), (.milliseconds(300), 2)])
func endingStopsRepeatingAtItsLimit(step: Duration, expected: Int) throws {
  let clock = SteppedClock(step: step)
  let kills = KillCount()
  let groups = ChildGroups(
    signals: reachingEveryTime(kills), timer: clock.timer, endingKillLimit: .milliseconds(200))
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)

  groups.killAll()

  #expect(kills.count.load(ordering: .relaxed) == expected)
}

/// The client's ending repeats the kill of a group that every kill still reaches, as one forking again each time a
/// kill reaches it, for 3 s from the first ending, unless a test says otherwise, then warns of what it left: here
/// by a clock that moves only as the ending pauses, 100 ms each time, so the kill at 3 s is the last.
@Test(.timeLimit(.minutes(1))) func endingRepeatsTheKillsOfAGroupForkingForeverForThreeSeconds() throws {
  let clock = SteppedClock(step: .milliseconds(100))
  let kills = KillCount()
  let told = Mutex<[Int]>([])
  let groups = ChildGroups(
    signals: reachingEveryTime(kills), timer: clock.timer,
    leftRunning: { members in told.withLock { $0.append(members) } })
  groups.hold(leaders[0], in: try #require(groups.reserve()))

  groups.killAll()

  #expect(kills.count.load(ordering: .relaxed) == 31)
  #expect(clock.now == .seconds(3))
  #expect(told.withLock { $0 } == [1])
}

/// A group with nothing left in it ends the client's ending after the two rounds that find nothing, one pause
/// apart, long before the limit, and tells nothing.
@Test(.timeLimit(.minutes(1))) func endingOfAQuietGroupEndsAfterOnePause() throws {
  let clock = SteppedClock(step: .milliseconds(1))
  let recorder = SignalRecorder()
  let told = Mutex<[Int]>([])
  let groups = ChildGroups(
    signals: recorder.signals, timer: clock.timer,
    leftRunning: { members in told.withLock { $0.append(members) } })
  groups.hold(leaders[0], in: try #require(groups.reserve()))

  groups.killAll()

  #expect(recorder.sent == endingKills(of: [leaders[0]]))
  #expect(clock.now == .milliseconds(1))
  #expect(told.withLock { $0 }.isEmpty)
}

/// Every group the ending holds is killed in the same rounds, within the one 3 s limit, not 3 s for each: here two
/// groups that every kill reaches, by a clock that moves only as the ending pauses.
@Test(.timeLimit(.minutes(1))) func endingKillsEveryGroupWithinOneLimit() throws {
  let clock = SteppedClock(step: .milliseconds(100))
  let kills = KillCount()
  let groups = ChildGroups(signals: reachingEveryTime(kills), timer: clock.timer)
  for leader in leaders { groups.hold(leader, in: try #require(groups.reserve())) }

  groups.killAll()

  #expect(kills.count.load(ordering: .relaxed) == 2 * 31)
  #expect(clock.now == .seconds(3))
}

/// A group held as the client ends shares the 3 s of the ending that began first: here held 2.9 s after it, and
/// reached by every kill, by a clock that moves 30 ms as each kill pauses, so it is killed at 2.9 s, 2.93 s, 2.96 s,
/// 2.99 s and, past the limit, 3.02 s.
@Test(.timeLimit(.minutes(1))) func groupHeldAsTheClientEndsSharesTheEndingsThreeSeconds() throws {
  let clock = SteppedClock(step: .milliseconds(30))
  let kills = KillCount()
  let groups = ChildGroups(signals: reachingEveryTime(kills), timer: clock.timer)
  let slot = try #require(groups.reserve())

  groups.killAll()
  clock.advance(by: .milliseconds(2_900))
  groups.hold(leaders[0], in: slot)

  #expect(kills.count.load(ordering: .relaxed) == 5)
}

/// A group whose kills reach nothing while members are counted in it, as with another user's process, is counted
/// until the limit, with a wait before each round after the first: a few pauses, then back-offs. Here two members
/// are counted, by a clock that moves 1 ms as the ending pauses and 10 ms as it backs off, so that its three pauses
/// and 300 back-offs take it past 3 s.
@Test(.timeLimit(.minutes(1))) func endingOfAGroupItCannotKillWaitsBeforeEachRoundUntilTheLimit() throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let kills = KillCount()
  let told = Mutex<[Int]>([])
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in
        kills.count.add(1, ordering: .relaxed)
        return false
      },
      members: { _ in 2 }),
    timer: clock.timer, leftRunning: { members in told.withLock { $0.append(members) } })
  groups.hold(leaders[0], in: try #require(groups.reserve()))

  #expect(groups.killAll() == 2)

  let pauses = clock.pauses.load(ordering: .relaxed)
  let backOffs = clock.backOffs.load(ordering: .relaxed)
  #expect(kills.count.load(ordering: .relaxed) == pauses + backOffs + 1)
  #expect(pauses == 3)
  #expect(backOffs == 300)
  #expect(clock.now == .milliseconds(3_003))
  #expect(told.withLock { $0 } == [2])
}

/// The ending's kills run at the user-interactive quality of service, so that a busy Mac runs them ahead of the
/// work it kills, and the thread's own is put back after: here a thread of the test's own, at the utility one.
@Test(.timeLimit(.minutes(1))) func endingKillsAtTheUserInteractiveQualityOfServiceThenPutsItBack() throws {
  let duringKill = Mutex<qos_class_t?>(nil)
  let after = Mutex<qos_class_t?>(nil)
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in
        duringKill.withLock { $0 = $0 ?? qos_class_self() }
        return false
      },
      members: { _ in 0 }))
  groups.hold(leaders[0], in: try #require(groups.reserve()))

  let ending = inBackground {
    guard pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) == 0 else { return }
    groups.killAll()
    after.withLock { $0 = qos_class_self() }
  }

  try #require(ending.wait(timeout: .now() + .seconds(45)) == .success)
  #expect(duringKill.withLock { $0 } == QOS_CLASS_USER_INTERACTIVE)
  #expect(after.withLock { $0 } == QOS_CLASS_UTILITY)
}

/// A group held once the client is ending is killed on the thread holding it at the user-interactive quality of
/// service too, so that an ending waiting for that kill does not wait on a slower thread, and the thread's own is
/// put back after: here a queue's thread, at the utility one, as a lookup holds its group on a queue's thread.
@Test(.timeLimit(.minutes(1))) func groupHeldAsTheClientEndsIsKilledAtTheUserInteractiveQuality() throws {
  let duringKill = Mutex<qos_class_t?>(nil)
  let after = Mutex<qos_class_t?>(nil)
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in
        duringKill.withLock { $0 = $0 ?? qos_class_self() }
        return false
      },
      members: { _ in 0 }))
  let slot = try #require(groups.reserve())
  groups.killAll()

  let held = DispatchSemaphore(value: 0)
  DispatchQueue(label: "test.utility", qos: .utility).async {
    groups.hold(leaders[0], in: slot)
    after.withLock { $0 = qos_class_self() }
    held.signal()
  }

  try #require(held.wait(timeout: .now() + .seconds(45)) == .success)
  #expect(duringKill.withLock { $0 } == QOS_CLASS_USER_INTERACTIVE)
  #expect(after.withLock { $0 } == QOS_CLASS_UTILITY)
}

/// The exit handler's ending ignores SIGINT, SIGTERM and SIGHUP, as a Ctrl-C, the terminal closing or `kill` sends
/// them once the terminal is let go, so that none of them ends the client before its kills are over. The client is
/// an exit test's process, which sends itself each of them as the ending's first kill is sent, and tells how many
/// kills it sent once the ending is over.
@Test(.timeLimit(.minutes(1))) func exitHandlersEndingIsNotCutShortByATerminatingSignal() async throws {
  let client = try #require(
    await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
      let kills = KillCount()
      let groups = ChildGroups.ofTheClient(
        signals: ProcessSignals(
          process: { _, _ in },
          group: { _, _ in
            if kills.count.add(1, ordering: .relaxed).newValue == 1 {
              for signal in [SIGINT, SIGTERM, SIGHUP] { _ = kill(getpid(), signal) }
            }
            return false
          },
          members: { _ in 0 }))
      guard let slot = groups.reserve() else { exit(EXIT_FAILURE) }
      groups.hold(leaders[0], in: slot)

      ChildGroups.endAtExit(groups)
      try FileHandle.standardOutput.write(
        contentsOf: Data("\nkills \(kills.count.load(ordering: .relaxed))\n".utf8))
      exit(EXIT_SUCCESS)
    })

  #expect(String(decoding: client.standardOutputContent, as: UTF8.self).contains("\nkills 2\n"))
}

/// Any other ending leaves the terminating signals as they were: tests end the groups they make in this process,
/// and a terminating signal's ending is ended by that signal. The ending is an exit test's process's, as opening a
/// terminal in this one changes them too.
@Test(.timeLimit(.minutes(1))) func endingLeavesTheTerminatingSignalsAsTheyWere() async {
  await #expect(processExitsWith: .success) {
    func dispositions() -> [Int] {
      [SIGINT, SIGTERM, SIGHUP].map { signal in
        var action = sigaction()
        _ = sigaction(signal, nil, &action)
        return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
      }
    }
    let before = dispositions()
    let groups = ChildGroups(signals: SignalRecorder().signals)
    guard let slot = groups.reserve() else { exit(EXIT_FAILURE) }
    groups.hold(leaders[0], in: slot)

    groups.killAll()

    exit(dispositions() == before ? EXIT_SUCCESS : EXIT_FAILURE)
  }
}

/// The exit handler's ending is not cut short by a terminating signal while the terminal is still open, as when
/// what reads it has yet to let it go: the signal's own ending waits for the kills, and the process exits once the
/// exit handler's are over, having warned of what they left. Here the client sends itself SIGINT as the first kill
/// is sent (``endAtExitSignalingItself(lettingGoOfTheTerminal:)``).
@Test(.timeLimit(.minutes(1))) func exitEndingIsNotCutShortByASignalWithTheTerminalOpen() async throws {
  let client = try #require(
    await #expect(
      processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]
    ) {
      try endAtExitSignalingItself(lettingGoOfTheTerminal: false)
    })

  try await expectEndedAtExit(client)
}

/// The exit handler's ending is not cut short by a terminating signal once the terminal is let go during it, as
/// the last reference to it can be: the terminal leaves the signals ignored. Here the client lets go of it, then
/// sends itself SIGINT, as the first kill is sent (``endAtExitSignalingItself(lettingGoOfTheTerminal:)``).
@Test(.timeLimit(.minutes(1))) func exitEndingIsNotCutShortByASignalAsTheTerminalIsLetGo() async throws {
  let client = try #require(
    await #expect(
      processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]
    ) {
      try endAtExitSignalingItself(lettingGoOfTheTerminal: true)
    })

  try await expectEndedAtExit(client)
}

/// The client's ending backs off for 10 ms once its kills reach nothing while members are left, so that counting a
/// member it cannot kill does not keep the system's process list busy for its 3 s, and pauses for less between
/// other rounds: the fastest of a few pauses is shorter than any back-off.
@Test(.timeLimit(.minutes(1))) func endingBacksOffLongerThanItPauses() throws {
  let clock = ContinuousClock()
  func took(_ wait: () -> Void) -> Duration {
    let start = clock.now
    wait()
    return clock.now - start
  }

  #expect(took(KillTimer.system.backOff) >= .milliseconds(10))
  let fastestPause = try #require((0..<20).map { _ in took(KillTimer.system.pause) }.min())
  #expect(fastestPause < .milliseconds(10))
}

/// A run's own kill of its child's group keeps to half a second, as an interrupt waits for it, whatever the
/// ending's limit.
@Test(.timeLimit(.minutes(1))) func runsKillKeepsItsOwnLimit() {
  #expect(ChildGroups().groupKillLimit == .milliseconds(500))
  #expect(ChildGroups(endingKillLimit: .seconds(9)).groupKillLimit == .milliseconds(500))
}

/// The ending gives how many processes were left in the groups it killed once its limit passed: here two groups,
/// whose kills reach nothing and in each of which the count finds two members, by a clock that moves only as the
/// ending pauses.
@Test(.timeLimit(.minutes(1))) func endingGivesHowManyWereLeft() throws {
  let clock = SteppedClock(step: .milliseconds(30))
  let groups = ChildGroups(
    signals: ProcessSignals(process: { _, _ in }, group: { _, _ in false }, members: { _ in 2 }),
    timer: clock.timer, endingKillLimit: .milliseconds(200))
  for leader in leaders { groups.hold(leader, in: try #require(groups.reserve())) }

  #expect(groups.killAll() == 4)
}

/// An ending whose kills left processes in the groups it took tells how many, once: a second ending takes none of
/// those groups again, so it tells nothing. Here the kills reach nothing and the count finds two members in each of
/// two groups, by a clock that moves only as the ending pauses.
@Test(.timeLimit(.minutes(1))) func endingTellsOnceWhatItLeftRunning() throws {
  let clock = SteppedClock(step: .milliseconds(30))
  let told = Mutex<[Int]>([])
  let groups = ChildGroups(
    signals: ProcessSignals(process: { _, _ in }, group: { _, _ in false }, members: { _ in 2 }),
    timer: clock.timer, endingKillLimit: .milliseconds(200),
    leftRunning: { members in told.withLock { $0.append(members) } })
  for leader in leaders { groups.hold(leader, in: try #require(groups.reserve())) }

  groups.killAll()
  #expect(told.withLock { $0 } == [4])
  groups.killAll()
  #expect(told.withLock { $0 } == [4])
}

/// An ending that leaves nothing running tells nothing.
@Test(.timeLimit(.minutes(1))) func endingThatLeavesNothingTellsNothing() throws {
  let recorder = SignalRecorder()
  let told = Mutex<[Int]>([])
  let groups = ChildGroups(
    signals: recorder.signals, leftRunning: { members in told.withLock { $0.append(members) } })
  groups.hold(leaders[0], in: try #require(groups.reserve()))

  groups.killAll()

  #expect(recorder.sent == endingKills(of: [leaders[0]]))
  #expect(told.withLock { $0 }.isEmpty)
}

/// The warning of what the ending left running is one log line on standard error, as the client's others are,
/// written only once the terminal is restored, so never over the TUI's screen in raw mode.
@Test(.timeLimit(.minutes(1))) func leftRunningIsWarnedOnceTheTerminalIsRestored() {
  let events = Mutex<[String]>([])

  ChildGroups.warnLeftRunning(
    3, restoring: { events.withLock { $0.append("restored") } },
    writing: { line in events.withLock { $0.append(line) } })

  #expect(events.withLock { $0 } == ["restored", "warning tui_quit_left_running members=3\n"])
}

/// The client's warning of what its ending left running does not wait on a standard error that has stopped
/// reading, as a stalled connection's has, and leaves its flags as they were. The client is an exit test's process,
/// whose standard error is a pipe filled to the brim that nothing reads; an alarm ends it, failed, if it waits. It
/// exits itself, as the client does, before the test's own process would write to that standard error.
@Test(.timeLimit(.minutes(1))) func leftRunningWarningDoesNotWaitOnAFullStandardError() async {
  await #expect(processExitsWith: .success) {
    _ = alarm(20)
    let flags = try fillAPipeOntoStandardError()
    let raises = fcntl(STDERR_FILENO, F_GETNOSIGPIPE)

    ChildGroups.warnOfLeftRunning(3)

    try #require(fcntl(STDERR_FILENO, F_GETFL) == flags)
    try #require(fcntl(STDERR_FILENO, F_GETNOSIGPIPE) == raises)
    exit(EXIT_SUCCESS)
  }
}

/// The client's warning of what its ending left running neither ends the client nor stops its exit when standard
/// error is closed: the exit handlers after it still run. The client is an exit test's process, which exits as the
/// client does, and whose last exit handler tells it ran.
@Test(.timeLimit(.minutes(1))) func leftRunningWarningSurvivesAClosedStandardError() async throws {
  let client = try #require(
    await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
      tellWhenTheExitHandlersRan()
      try #require(close(STDERR_FILENO) == 0)

      ChildGroups.warnOfLeftRunning(3)
      exit(EXIT_SUCCESS)
    })

  #expect(String(decoding: client.standardOutputContent, as: UTF8.self).contains("\nexit handlers ran\n"))
}

/// Nor when standard error is a pipe whose reader is gone, where a write raises SIGPIPE, which would end the client.
/// The system raises it at the process, where a thread that does not hold it off takes it: so the client lets this
/// one take it, as the main thread, which runs the exit handlers, does. The pipe raises it until the warning turns
/// that off, and the warning's write is the one that finds the reader gone.
@Test(.timeLimit(.minutes(1))) func leftRunningWarningSurvivesAStandardErrorWithNoReader() async throws {
  let client = try #require(
    await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
      tellWhenTheExitHandlersRan()
      var ends: [Int32] = [0, 0]
      try #require(pipe(&ends) == 0 && close(ends[0]) == 0 && dup2(ends[1], STDERR_FILENO) != -1)
      try #require(fcntl(STDERR_FILENO, F_GETNOSIGPIPE) == 0)
      _ = signal(SIGPIPE, SIG_DFL)
      var brokenPipe = sigset_t()
      sigemptyset(&brokenPipe)
      sigaddset(&brokenPipe, SIGPIPE)
      try #require(pthread_sigmask(SIG_UNBLOCK, &brokenPipe, nil) == 0)
      errno = 0

      ChildGroups.warnOfLeftRunning(3)

      // Nothing the warning calls after its write sets the error, as it succeeds.
      try #require(errno == EPIPE)
      try #require(fcntl(STDERR_FILENO, F_GETNOSIGPIPE) == 0)
      exit(EXIT_SUCCESS)
    })

  #expect(String(decoding: client.standardOutputContent, as: UTF8.self).contains("\nexit handlers ran\n"))
}

/// The client's own groups warn on standard error of what their ending left running, once it has gone on for its
/// whole limit, as a group that never empties keeps it going. The client is an exit test's process, whose groups are
/// made as the client's are, but with kills sent nowhere that each find two members.
@Test(.timeLimit(.minutes(1))) func clientsGroupsWarnOfWhatTheirEndingLeftRunning() async throws {
  let client = try #require(
    await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
      let groups = ChildGroups.ofTheClient(
        signals: ProcessSignals(process: { _, _ in }, group: { _, _ in false }, members: { _ in 2 }))
      guard let slot = groups.reserve() else { exit(EXIT_FAILURE) }
      groups.hold(leaders[0], in: slot)

      tellingHowLongItTook { groups.killAll() }
      exit(EXIT_SUCCESS)
    })

  #expect(
    String(decoding: client.standardErrorContent, as: UTF8.self).contains(
      "warning tui_quit_left_running members=2\n"))
  try expectEndingTookTheWholeLimit(client)
}

/// Runs `ending` and tells on standard output how long it took, by the clock the ending keeps its limit by, from a
/// time read before it can begin.
private func tellingHowLongItTook(_ ending: () -> Void) {
  let start = ContinuousClock.now
  ending()
  let took = Int64(((ContinuousClock.now - start) / .microseconds(1)).rounded(.down))
  try? FileHandle.standardOutput.write(contentsOf: Data("\nending took \(took) microseconds\n".utf8))
}

/// Expects the client's ending, as it told by ``tellingHowLongItTook(_:)``, to have gone on for the whole 3 s
/// docs/tui.md promises a group that does not empty, not the client's own limit, which a change could cut short. The
/// tolerance is only for the ending reading its clock just before it is marked as begun.
private func expectEndingTookTheWholeLimit(_ client: ExitTest.Result) throws {
  let told = String(decoding: client.standardOutputContent, as: UTF8.self)
    .firstMatch(of: /\nending took (\d+) microseconds\n/)
  let took = try #require(told.flatMap { Int64($0.1) })
  #expect(.microseconds(took) >= .seconds(3) - .milliseconds(50), "ended after \(took) µs")
}

/// A round is one that reaches a process when any of its groups' kills does, whichever group comes last: here the
/// first of two groups is reached in the first two rounds only, the second never, and the count finds nothing left,
/// so the kill ends after two more rounds.
@Test(.timeLimit(.minutes(1))) func killReachesAProcessWhenAnyGroupsKillDoes() {
  let clock = SteppedClock(step: .milliseconds(1))
  let firstKills = KillCount()
  let signals = ProcessSignals(
    process: { _, _ in },
    group: { group, _ in
      guard group == leaders[0] else { return false }
      return firstKills.count.add(1, ordering: .relaxed).newValue <= 2
    },
    members: { _ in 0 })

  let left = ChildProcess.killedUntilEmpty(
    signals: signals, timer: clock.timer, until: .seconds(30)
  ) { visit in
    visit(leaders[0])
    visit(leaders[1])
  }

  #expect(left == 0)
  #expect(firstKills.count.load(ordering: .relaxed) == 4)
}

/// A kill whose thread is held up past the deadline in its second round, as on a busy Mac, is followed by one more
/// round: the deadline is read before each kill, so the last kill comes after it. Here every kill reaches a process,
/// by a clock that moves only as the kill pauses, and as the second kill is sent.
@Test(.timeLimit(.minutes(1))) func killHeldUpInALaterRoundKillsOnceMoreAfterTheDeadline() {
  let clock = SteppedClock(step: .milliseconds(1))
  let kills = KillCount()
  let signals = ProcessSignals(
    process: { _, _ in },
    group: { _, _ in
      if kills.count.add(1, ordering: .relaxed).newValue == 2 { clock.advance(by: .seconds(1)) }
      return true
    },
    members: { _ in 1 })

  let left = ChildProcess.killedUntilEmpty(
    signals: signals, timer: clock.timer, until: .milliseconds(200)
  ) { visit in visit(leaders[0]) }

  #expect(left == 1)
  #expect(kills.count.load(ordering: .relaxed) == 3)
}

/// A group whose members fill the list the count reads is counted as one more, as some may have been left out: so
/// the kill goes on rather than end on a count that is short.
@Test(.timeLimit(.minutes(1)), arguments: [(511, 511), (512, 513)])
func countOfAFullListIsOneMore(listed: Int, counted: Int) {
  let members = ChildProcess.runningMembers(
    of: leaders[0],
    listing: { _, pids in
      for index in 0..<min(listed, pids.count) { pids[index] = pid_t(index + 2) }
      return min(listed, pids.count)
    },
    notExited: { _ in true })

  #expect(members == counted)
}

/// The sweep finishes off a group a run killed whose kills still reach a process, as one forking again as it is
/// killed: here for the first second of the sweep, by a clock that moves as the sweep pauses, so it tells that it
/// finished the group off, and frees its slot, well before its limit.
@Test(.timeLimit(.minutes(1))) func sweepFinishesOffAGroupThatKeepsForking() throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in }, group: { _, _ in clock.now < .seconds(1) }, members: { _ in 0 }),
    timer: clock.timer)
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let told = SweepOutcomes()

  try #require(groups.sweep(slot, leftRunning: told.leftRunning, finishedOff: told.finishedOff))

  try #require(told.arrived(within: .seconds(45)))
  #expect(told.finished == 1)
  #expect(told.left.isEmpty)
  #expect(clock.now >= .seconds(1) && clock.now < .seconds(2))
  #expect(everySlotIsFree(in: groups))
}

/// The sweep watches a group a run killed for its window before it ends on rounds that find nothing, so that a
/// process a fork still under way adds to the group is killed: here one is reached 150 ms into the sweep, by a clock
/// that moves as the sweep pauses, within a window of 200 ms.
@Test(.timeLimit(.minutes(1))) func sweepWatchesAGroupForAForkStillUnderWay() throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let joined = Atomic(false)
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in clock.now >= .milliseconds(150) && !joined.exchange(true, ordering: .relaxed) },
      members: { _ in 0 }),
    timer: clock.timer, sweepWatch: .milliseconds(200))
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let told = SweepOutcomes()

  try #require(groups.sweep(slot, leftRunning: told.leftRunning, finishedOff: told.finishedOff))

  try #require(told.arrived(within: .seconds(45)))
  #expect(told.finished == 1)
  #expect(clock.now >= .milliseconds(200))
}

/// The sweep's watch goes round at the pause, not the back-off, once its rounds are quiet: a process that joins the
/// group then has a pause to fork or leave the group in before it is killed. Here the first kill reaches one, and
/// then none does, by a clock that moves as the sweep pauses, within a window of 200 ms.
@Test(.timeLimit(.minutes(1))) func sweepWatchesAtThePause() throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let reached = Atomic(false)
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in !reached.exchange(true, ordering: .relaxed) },
      members: { _ in 0 }),
    timer: clock.timer, sweepWatch: .milliseconds(200))
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let told = SweepOutcomes()

  try #require(groups.sweep(slot, leftRunning: told.leftRunning, finishedOff: told.finishedOff))

  try #require(told.arrived(within: .seconds(45)))
  #expect(clock.backOffs.load(ordering: .relaxed) == 0)
  #expect(clock.now >= .milliseconds(200) && clock.now <= .milliseconds(201))
}

/// The sweep tells what became of the groups whose sweeps ended in a round only once it has let go of all their
/// slots, so that none is still held while it reaps their leaders and tells: here two groups whose sweeps end in the
/// same round, as the first kill of each reaches a process and none after it does, each telling whether every slot
/// was free as it was told. The second is handed over while the first's kills still reach one, by a clock that
/// moves as the sweep pauses.
@Test(.timeLimit(.minutes(1))) func sweepTellsOnceItHasLetGoOfEveryGroupThatEndedInTheRound() throws {
  let laterKilled = Atomic(false)
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { group, _ in
        guard group == leaders[1] else { return !laterKilled.load(ordering: .sequentiallyConsistent) }
        return !laterKilled.exchange(true, ordering: .sequentiallyConsistent)
      },
      members: { _ in 0 }),
    timer: SteppedClock(step: .milliseconds(1)).timer, sweepLimit: .seconds(3_600), sweepWatch: .zero)
  let freeAsTold = Mutex<[Bool]>([])
  let told = DispatchSemaphore(value: 0)
  let finishedOff: @Sendable () -> Void = {
    freeAsTold.withLock { $0.append(everySlotIsFree(in: groups)) }
    told.signal()
  }
  let first = try #require(groups.reserve())
  let second = try #require(groups.reserve())
  groups.hold(leaders[0], in: first)
  groups.hold(leaders[1], in: second)

  let leftRunning: @Sendable (Int) -> Void = { _ in }
  try #require(groups.sweep(first, leftRunning: leftRunning, finishedOff: finishedOff))
  try #require(groups.sweep(second, leftRunning: leftRunning, finishedOff: finishedOff))

  for _ in 0..<2 { try #require(told.wait(timeout: .now() + .seconds(45)) == .success) }
  #expect(freeAsTold.withLock { $0 } == [true, true])
}

/// A group whose kills still reach a process once the sweep's 3 s are over is warned of, with how many are left,
/// and stays parked, for the client's ending to kill: here every kill reaches one, by a clock that moves as the
/// sweep, and then the ending, pause.
@Test(.timeLimit(.minutes(1))) func sweepGivesUpAtItsLimitAndLeavesTheGroupParked() throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let kills = KillCount()
  let groups = ChildGroups(
    signals: reachingEveryTime(kills), timer: clock.timer, endingKillLimit: .milliseconds(20))
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let told = SweepOutcomes()

  try #require(groups.sweep(slot, leftRunning: told.leftRunning, finishedOff: told.finishedOff))

  try #require(told.arrived(within: .seconds(45)))
  #expect(told.left == [1])
  #expect(told.finished == 0)
  #expect(clock.now >= .seconds(3))
  let swept = kills.count.load(ordering: .relaxed)
  #expect(groups.killAll() == 1)
  let ended = kills.count.load(ordering: .relaxed)
  #expect(ended > swept)
  #expect(groups.killAll() == 0)
  #expect(kills.count.load(ordering: .relaxed) == ended)
}

/// A client that begins to end during a sweep takes the group being swept: the sweep stops at its next round and
/// leaves the group parked, telling nothing, and the ending kills it and reaps its leader. Here the leader is a
/// child of this process that has exited, and the sweep's first kill waits until the ending has begun.
@Test(.timeLimit(.minutes(1))) func endingTakesTheGroupOfASweepUnderWay() throws {
  let leader = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(leader) }
  try #require(waitUntilExited(leader))
  let gate = KillGate()
  let endingKills = KillCount()
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in
        if !gate.passThroughOnce() { endingKills.count.add(1, ordering: .relaxed) }
        return true
      },
      members: { _ in 1 }),
    timer: SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10)).timer,
    endingKillLimit: .milliseconds(20))
  let slot = try #require(groups.reserve())
  groups.hold(leader, in: slot)
  let told = SweepOutcomes()
  try #require(groups.sweep(slot, leftRunning: told.leftRunning, finishedOff: told.finishedOff))
  // Before the leader's own reap: the ending stops the sweep, which never reaps a group it leaves members in, and
  // reaps the leader itself.
  defer {
    gate.open()
    groups.killAll()
  }
  try #require(gate.reached(within: .seconds(45)))

  let ending = inBackground { groups.killAll() }
  // The ending has begun once it refuses a slot.
  let begun = ContinuousClock.now + .seconds(45)
  while groups.reserve().map({ groups.release($0) }) != nil, ContinuousClock.now < begun { usleep(1_000) }
  gate.open()

  try #require(ending.wait(timeout: .now() + .seconds(45)) == .success)
  #expect(!told.arrived(within: .milliseconds(100)))
  #expect(endingKills.count.load(ordering: .relaxed) > 0)
  #expect(!isUnreaped(leader))
}

/// While the sweep holds every slot, no run is started: the run fails as it would with no process to be had. Here
/// the sweep's first kill waits until the run has failed.
@Test(.timeLimit(.minutes(1))) func runIsRefusedWhileSweepsHoldEverySlot() async throws {
  let gate = KillGate()
  defer { gate.open() }
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in
        _ = gate.passThroughOnce()
        return false
      },
      members: { _ in 0 }),
    sweepWatch: .zero)
  let told = SweepOutcomes()
  for index in 0..<ChildGroups.capacity {
    let slot = try #require(groups.reserve())
    groups.hold(pid_t.max - 1000 - pid_t(index), in: slot)
    try #require(groups.sweep(slot, leftRunning: told.leftRunning, finishedOff: told.finishedOff))
  }
  try #require(gate.reached(within: .seconds(45)))

  await #expect(throws: ChildProcessFailure.cannotStart(EAGAIN)) {
    try await ChildProcess.run("/usr/bin/true", [], environment: [:], timeout: .seconds(10), groups: groups)
  }
  gate.open()
}

/// However many groups are being swept, one thread at a time sweeps them all: here 64, handed over at once from as
/// many threads, each of whose first kill reaches a process, so that each is told finished off. Each kill lingers,
/// so that two sent at once would be seen.
@Test(.timeLimit(.minutes(1))) func oneThreadAtATimeSweepsEveryGroup() throws {
  let killing = Atomic(0)
  let mostKillingAtOnce = Atomic(0)
  let reached = Mutex<Set<pid_t>>([])
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { group, _ in
        let now = killing.add(1, ordering: .sequentiallyConsistent).newValue
        mostKillingAtOnce.max(now, ordering: .sequentiallyConsistent)
        usleep(200)
        killing.subtract(1, ordering: .sequentiallyConsistent)
        return reached.withLock { $0.insert(group).inserted }
      },
      members: { _ in 0 }),
    sweepWatch: .milliseconds(20))
  let told = SweepOutcomes()
  let slots = try (0..<ChildGroups.capacity).map { index in
    let slot = try #require(groups.reserve())
    groups.hold(pid_t.max - 1000 - pid_t(index), in: slot)
    return slot
  }
  let handedOver = Atomic(0)
  DispatchQueue.concurrentPerform(iterations: slots.count) { index in
    if groups.sweep(slots[index], leftRunning: told.leftRunning, finishedOff: told.finishedOff) {
      handedOver.add(1, ordering: .relaxed)
    }
  }
  try #require(handedOver.load(ordering: .relaxed) == ChildGroups.capacity)

  let deadline = ContinuousClock.now + .seconds(45)
  while told.finished < ChildGroups.capacity, ContinuousClock.now < deadline { usleep(1_000) }
  #expect(told.finished == ChildGroups.capacity)
  #expect(mostKillingAtOnce.load(ordering: .sequentiallyConsistent) == 1)
}

/// A group held once the shared limit has passed is still killed: the first kill and its one repeat, even past it.
@Test(.timeLimit(.minutes(1))) func endingKillsAGroupHeldPastItsLimit() throws {
  let clock = SteppedClock(step: .milliseconds(30))
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals, timer: clock.timer, endingKillLimit: .milliseconds(200))
  let slot = try #require(groups.reserve())

  groups.killAll()
  clock.advance(by: .milliseconds(300))
  groups.hold(leaders[0], in: slot)

  #expect(recorder.sent == endingKills(of: [leaders[0]]))
}

/// The limit runs from the first ending: neither a second ending nor a group held afterward starts its own.
@Test(.timeLimit(.minutes(1))) func endingRepeatsShareOneLimit() throws {
  let clock = SteppedClock(step: .milliseconds(30))
  let kills = KillCount()
  let groups = ChildGroups(
    signals: reachingEveryTime(kills), timer: clock.timer, endingKillLimit: .milliseconds(200))
  let within = try #require(groups.reserve())
  let past = try #require(groups.reserve())

  groups.killAll()
  clock.advance(by: .milliseconds(150))
  // What a second ending repeats until: asked here, as a test cannot give one a group to kill, since a group held
  // during an ending is killed by its hold.
  #expect(groups.beginEnding() == 200_000_000)
  groups.killAll()
  groups.hold(leaders[0], in: within)

  // At 150 ms, 180 ms and 210 ms.
  #expect(kills.count.load(ordering: .relaxed) == 3)
  groups.hold(leaders[1], in: past)
  // Past the limit: the kill and its one repeat.
  #expect(kills.count.load(ordering: .relaxed) == 5)
}

/// A group being signaled is not forgotten, and so its leader not reaped, until the signal is sent.
@Test(.timeLimit(.minutes(1))) func forgettingWaitsOutASignalUnderWay() throws {
  let recorder = SignalRecorder(holdingTheFirst: true)
  // So that no thread is left waiting if the test stops early.
  defer { recorder.releaseTheFirst() }
  let groups = ChildGroups(signals: recorder.signals)
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let ending = inBackground { groups.killAll() }
  try #require(recorder.firstArrived(within: .seconds(45)))

  let forgetting = inBackground { groups.forget(slot) }

  #expect(forgetting.wait(timeout: .now() + .milliseconds(100)) == .timedOut)
  recorder.releaseTheFirst()
  #expect(forgetting.wait(timeout: .now() + .seconds(45)) == .success)
  #expect(ending.wait(timeout: .now() + .seconds(45)) == .success)
}

/// A child that exits on its own is forgotten, so that no cancel signals it, but its group stays held, parked once
/// its run is over, for the client's ending to kill. One still running is held too.
@Test(.timeLimit(.minutes(1))) func childThatExitsIsParkedForTheEnding() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let exited = try #require(RunningChild(groups: groups))
  let running = try #require(RunningChild(groups: groups))
  defer { running.finished() }
  exited.started(leaders[0])
  running.started(leaders[1])

  exited.exited()
  #expect(exited.isForgotten)
  exited.finished()
  #expect(recorder.sent.isEmpty)
  groups.killAll()

  #expect(recorder.sent == endingKills(of: [leaders[0], leaders[1]]))
}

/// A child that exits on its own, whose group the client's ending kills before its run is over, is reaped as the run
/// ends, as its group can no longer be parked: nothing else would reap it. The signal is only recorded.
@Test(.timeLimit(.minutes(1))) func childWhoseGroupTheEndingKilledIsReapedAsItsRunEnds() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let child = try #require(RunningChild(groups: groups))
  let leader = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(leader) }
  child.started(leader)
  try #require(waitUntilExited(leader))

  child.exited()
  groups.killAll()
  child.finished()

  #expect(recorder.sent == endingKills(of: [leader]))
  #expect(!isUnreaped(leader))
}

/// A child its run killed is left unreaped as its run ends, for the sweep, which reaps it once it is done with its
/// group: here once its first kill, held until the run is over, has gone through. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func killedChildIsReapedByTheSweep() async throws {
  let gate = KillGate()
  let recorder = SignalRecorder()
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: recorder.signals.process,
      group: { group, signal in
        let ran = recorder.signals.group(group, signal)
        if signal == SIGKILL, recorder.sent.contains(.process(group, SIGKILL)) { _ = gate.passThroughOnce() }
        return ran
      }),
    sweepWatch: .zero)
  let child = try #require(RunningChild(groups: groups))
  let leader = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(leader) }
  child.started(leader)
  try #require(waitUntilExited(leader))
  child.kill()

  child.exited()
  child.finished()
  // Before the leader's own reap, so that the sweep cannot reap a pid that reap freed.
  defer {
    gate.open()
    waitUntilReaped(leader)
  }
  try #require(gate.reached(within: .seconds(45)))

  #expect(isUnreaped(leader))
  gate.open()
  #expect(await isGone(leader, within: .seconds(45)))
}

/// A child its run killed, whose group the client's ending kills before its run is over, is reaped as its run ends,
/// as its group can no longer be handed to the sweep. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func killedChildWhoseGroupTheEndingKilledIsReapedAsItsRunEnds() throws {
  let groups = ChildGroups(signals: SignalRecorder().signals)
  let child = try #require(RunningChild(groups: groups))
  let leader = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(leader) }
  child.started(leader)
  try #require(waitUntilExited(leader))
  child.kill()

  child.exited()
  groups.killAll()
  child.finished()

  #expect(!isUnreaped(leader))
}

/// A reap of a pid that is no child of this process, as one reaped elsewhere would be, returns at once, without
/// trying again, as the system answers it with ECHILD: here this process's parent, and a pid no process has.
@Test(.timeLimit(.minutes(1))) func reapOfAPidThatIsNoChildReturnsAtOnce() {
  let clock = SteppedClock(step: .milliseconds(1))

  #expect(ChildProcess.reapExited(getppid(), timer: clock.timer))
  #expect(ChildProcess.reapExited(pid_t.max - 1, timer: clock.timer))
  #expect(clock.pauses.load(ordering: .relaxed) == 0)
}

/// A reap of a child that has not exited, which no caller should make, gives up once its limit has passed rather
/// than wait for the child, and leaves it as it is: here a sleeper, by the system's clock.
@Test(.timeLimit(.minutes(1))) func reapOfAChildStillRunningGivesUpAtItsLimit() throws {
  let sleeper = try spawnInThisGroup(["/bin/sleep", "30"])
  defer { killAndReap(sleeper) }
  let began = ContinuousClock.now

  let reaped = ChildProcess.reapExited(sleeper)

  let took = ContinuousClock.now - began
  #expect(!reaped)
  #expect(took >= ChildProcess.reapLimit && took < .seconds(5))
  #expect(kill(sleeper, 0) == 0 && !isUnreaped(sleeper))
}

/// A run's child left unreaped at the reap's limit is told of: here one that has not exited, though the run was
/// told it had, whose group the client's ending killed before its run was over. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func childLeftUnreapedIsToldOf() throws {
  let groups = ChildGroups(signals: SignalRecorder().signals, endingKillLimit: .milliseconds(20))
  let told = KillCount()
  let notReaped: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }
  let child = try #require(RunningChild(groups: groups, notReaped: notReaped))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)

  child.exited()
  groups.killAll()
  child.finished()

  #expect(told.count.load(ordering: .relaxed) == 1)
  #expect(kill(sleeper, 0) == 0)
}

/// A parked group whose leader is left unreaped as a slot is reserved stays parked, for the client's ending to kill,
/// as that leader has not exited: here one the run was told had exited on its own, though it has not, and is its
/// group's only member. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func parkedGroupWhoseLeaderIsLeftUnreapedStaysParked() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals, endingKillLimit: .milliseconds(20))
  let child = try #require(RunningChild(groups: groups))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.exited()
  child.finished()
  let told = KillCount()

  let reserved = groups.reserve(notReaped: { told.count.add(1, ordering: .relaxed) })
  if let reserved { groups.release(reserved) }
  groups.killAll()

  #expect(reserved != nil)
  #expect(told.count.load(ordering: .relaxed) == 1)
  #expect(recorder.sent.contains(.group(sleeper, SIGKILL)))
}

/// A run whose kill does not end its child, as SIGKILL cannot end one stuck in a hung file system, gives up waiting
/// for the child to exit once the exit wait limit has passed, and tells `notExited` once, whether it timed out or
/// was interrupted: here a sleeper, whose signals are only recorded, which is still running as the run ends. Without
/// the limit, the run would wait until the sleeper ended on its own.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func runGivesUpOnAChildItsKillDoesNotEnd(interrupted: Bool) async throws {
  let groups = ChildGroups(
    signals: SignalRecorder().signals, groupKillLimit: .milliseconds(20), exitWaitLimit: .milliseconds(50))
  let told = KillCount()
  let notExited: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }
  let child = Mutex<pid_t?>(nil)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    child.withLock { $0 = pid }
  }
  defer { if let pid = child.withLock({ $0 }) { killAndReap(pid) } }

  let running = Task {
    try await ChildProcess.run(
      "/bin/sleep", ["50"], environment: [:], timeout: interrupted ? .seconds(55) : .milliseconds(100),
      groups: groups, reading: reading, notExited: notExited)
  }
  if interrupted {
    try #require(await eventually { child.withLock { $0 } != nil })
    running.cancel()
  }
  await #expect(throws: interrupted ? ChildProcessFailure.canceled : .timedOut) { try await running.value }

  let pid = try #require(child.withLock { $0 })
  #expect(kill(pid, 0) == 0 && !hasExited(pid))
  #expect(told.count.load(ordering: .relaxed) == 1)
}

/// The wait for a killed child to exit looks again a pause apart at first, then a back-off apart, until its limit:
/// by a clock of the test's own, 50 pauses of 1 ms, then 15 back-offs of 10 ms, for a limit of 200 ms. The signals
/// are only recorded, so the sleeper never exits.
@Test(.timeLimit(.minutes(1))) func waitForAKilledChildPausesThenBacksOff() async throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let groups = ChildGroups(
    signals: SignalRecorder().signals, timer: clock.timer, groupKillLimit: .milliseconds(20),
    exitWaitLimit: .milliseconds(200))
  let child = Mutex<pid_t?>(nil)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    child.withLock { $0 = pid }
  }
  defer { if let pid = child.withLock({ $0 }) { killAndReap(pid) } }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sleep", ["20"], environment: [:], timeout: .milliseconds(100), groups: groups, reading: reading)
  }

  #expect(clock.pauses.load(ordering: .relaxed) == 50)
  #expect(clock.backOffs.load(ordering: .relaxed) == 15)
}

/// A killed child that exits slowly, but within the exit wait limit, is waited for, and not told of: here one whose
/// SIGKILL is sent half a second late, as a busy Mac can be slow to end a killed child. The limit is 30 s, past the
/// sleeper's own end, as the delayed `SIGKILL` goes by a queue a starved runner can hold up past the standard 5 s.
@Test(.timeLimit(.minutes(1))) func slowExitWithinTheLimitIsNotToldOf() async throws {
  let signals = ProcessSignals(
    process: { pid, signal in
      guard signal == SIGKILL else {
        _ = kill(pid, signal)
        return
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { _ = kill(pid, SIGKILL) }
    },
    group: { _, _ in false },
    members: { _ in 0 })
  let groups = ChildGroups(signals: signals, exitWaitLimit: .seconds(30))
  defer { groups.killAll() }
  let told = KillCount()
  let notExited: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }
  let child = Mutex<pid_t?>(nil)
  let reading = ChildReading(exitGrace: ChildReading.standard.exitGrace) { pid in
    child.withLock { $0 = pid }
  }

  await #expect(throws: ChildProcessFailure.timedOut) {
    try await ChildProcess.run(
      "/bin/sleep", ["30"], environment: [:], timeout: .milliseconds(200), groups: groups, reading: reading,
      notExited: notExited)
  }

  let pid = try #require(child.withLock { $0 })
  #expect(hasExited(pid))
  #expect(told.count.load(ordering: .relaxed) == 0)
}

/// A child its run killed but did not see exit keeps its group held, unreaped, as it may still run: its slot is not
/// given to another run, and the client's ending kills the group. Here a sleeper, whose signals are only recorded
/// until the ending, and sent on from then, so that the ending's kill ends it.
@Test(.timeLimit(.minutes(1))) func childItsKillDoesNotEndKeepsItsGroupHeldForTheEnding() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals, groupKillLimit: .milliseconds(20))
  let child = try #require(RunningChild(groups: groups))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()
  child.finished()

  let others = (1..<ChildGroups.capacity).compactMap { _ in groups.reserve() }
  let refused = groups.reserve() == nil
  others.forEach(groups.release)
  let sentBefore = recorder.sent.count
  recorder.startForwarding()
  groups.killAll()

  #expect(others.count == ChildGroups.capacity - 1)
  #expect(refused)
  #expect(recorder.sent.dropFirst(sentBefore).contains(.group(sleeper, SIGKILL)))
  let deadline = ContinuousClock.now + .seconds(45)
  while !hasExited(sleeper), ContinuousClock.now < deadline { usleep(1_000) }
  #expect(hasExited(sleeper))
}

/// A slot reserved while a kept group's leader has still not exited tells nothing of it, and leaves it kept: here a
/// sleeper alone in its group, as a parked leader is, whose signals are only recorded.
@Test(.timeLimit(.minutes(1))) func reserveLeavesAKeptGroupWhoseLeaderRunsAsItIs() throws {
  let groups = ChildGroups(signals: SignalRecorder().signals, groupKillLimit: .milliseconds(20))
  let told = KillCount()
  let notReaped: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }
  let child = try #require(RunningChild(groups: groups, notReaped: notReaped))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()
  child.finished()

  for _ in 1...2 {
    let reserved = groups.reserve(notReaped: notReaped)
    if let reserved { groups.release(reserved) }
  }

  #expect(told.count.load(ordering: .relaxed) == 0)
  #expect(!everySlotIsFree(in: groups))
  #expect(kill(sleeper, 0) == 0 && !isUnreaped(sleeper))
}

/// A kept group whose leader is later seen to exit is handed to the sweep as the next slot is reserved, and the sweep
/// reaps the leader and frees the slot. Here a sleeper the test kills itself, whose signals are only recorded.
@Test(.timeLimit(.minutes(1))) func keptGroupIsSweptOnceItsLeaderExits() throws {
  let groups = ChildGroups(
    signals: SignalRecorder().signals, groupKillLimit: .milliseconds(20), sweepWatch: .zero)
  let child = try #require(RunningChild(groups: groups))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()
  child.finished()
  _ = kill(sleeper, SIGKILL)
  try #require(waitUntilExited(sleeper))

  let reserved = try #require(groups.reserve())
  groups.release(reserved)

  #expect(waitUntilReaped(sleeper))
  #expect(everySlotIsFree(in: groups))
}

/// The sweep of a kept group tells whom its run named of what became of it: here a group whose kills are all taken
/// to reach a process, as one forking without pause would, so that the sweep gives up at its limit and tells
/// `leftRunning`. The sleeper is killed by the test.
@Test(.timeLimit(.minutes(1))) func keptGroupsSweepTellsItsRun() throws {
  let groups = ChildGroups(
    signals: ProcessSignals(process: { _, _ in }, group: { _, _ in true }, members: { _ in 0 }),
    groupKillLimit: .milliseconds(20), sweepLimit: .milliseconds(20), sweepWatch: .zero)
  let outcomes = SweepOutcomes()
  let child = try #require(
    RunningChild(groups: groups, leftRunning: outcomes.leftRunning, finishedOff: outcomes.finishedOff))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()
  child.finished()
  _ = kill(sleeper, SIGKILL)
  try #require(waitUntilExited(sleeper))

  let reserved = try #require(groups.reserve())
  groups.release(reserved)

  #expect(outcomes.arrived(within: .seconds(45)))
  #expect(outcomes.left == [1])
}

/// A kept group whose leader is no child any longer, as one reaped elsewhere, is forgotten as the next slot is
/// reserved, its slot freed and its group not signaled, as its group's id may be another's by then. Here a sleeper
/// the test kills and reaps itself, whose signals are only recorded.
@Test(.timeLimit(.minutes(1))) func keptGroupWhoseLeaderWasReapedElsewhereIsForgotten() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals, groupKillLimit: .milliseconds(20), sweepWatch: .zero)
  let child = try #require(RunningChild(groups: groups))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()
  child.finished()
  killAndReap(sleeper)
  let sentBefore = recorder.sent.count

  let reserved = try #require(groups.reserve())
  groups.release(reserved)

  #expect(everySlotIsFree(in: groups))
  #expect(recorder.sent.count == sentBefore)
}

/// The sweep of a kept group watches it for its window from when the group is handed over, once its leader is seen
/// to exit, not from when the group was kept: here the first kill reaches a process and none after it does, by a
/// clock that moves as the sweep pauses, within a window of 200 ms, the group handed over 300 ms after it was kept.
/// The sleeper is killed by the test.
@Test(.timeLimit(.minutes(1))) func keptGroupsSweepWatchesItFromItsHandOver() throws {
  let clock = SteppedClock(step: .milliseconds(1), backOff: .milliseconds(10))
  let handedOver = Atomic(false)
  let reached = Atomic(false)
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _, _ in },
      group: { _, _ in handedOver.load(ordering: .relaxed) && !reached.exchange(true, ordering: .relaxed) },
      members: { _ in 0 }),
    timer: clock.timer, groupKillLimit: .milliseconds(20), sweepWatch: .milliseconds(200))
  let outcomes = SweepOutcomes()
  let child = try #require(RunningChild(groups: groups, finishedOff: outcomes.finishedOff))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()
  child.finished()
  _ = kill(sleeper, SIGKILL)
  try #require(waitUntilExited(sleeper))
  clock.advance(by: .milliseconds(300))
  let handOver = clock.now
  handedOver.store(true, ordering: .relaxed)

  let reserved = try #require(groups.reserve())
  groups.release(reserved)

  try #require(outcomes.arrived(within: .seconds(45)))
  #expect(outcomes.finished == 1)
  #expect(clock.now >= handOver + .milliseconds(200))
}

/// The sweep takes only the groups handed to it: a kept group, whose leader still runs, stays kept while another
/// group is swept. The sweep's limit is zero, so that a kept group the sweep took would end in the same round as the
/// one handed over, before its leader is reaped. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func sweepLeavesAKeptGroupAlone() throws {
  let groups = ChildGroups(
    signals: SignalRecorder().signals, groupKillLimit: .milliseconds(20), sweepLimit: .zero,
    sweepWatch: .zero)
  let told = KillCount()
  let notReaped: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }
  let kept = try #require(RunningChild(groups: groups, notReaped: notReaped))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  kept.started(sleeper)
  kept.kill()
  kept.finished()
  let outcomes = SweepOutcomes()
  let swept = try #require(RunningChild(groups: groups, finishedOff: outcomes.finishedOff))
  let leader = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(leader) }
  swept.started(leader)
  try #require(waitUntilExited(leader))
  swept.kill()
  swept.exited()
  swept.finished()
  defer { waitUntilReaped(leader) }
  try #require(waitUntilReaped(leader))

  let reserved = groups.reserve(notReaped: notReaped)
  if let reserved { groups.release(reserved) }

  #expect(told.count.load(ordering: .relaxed) == 0)
  #expect(outcomes.left.isEmpty)
  #expect(!everySlotIsFree(in: groups))
}

/// A kept group whose ending came before its run was over is not reaped as the run ends, nor told of, as its leader
/// may still run. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func childKilledWhoseGroupTheEndingKilledIsNotReapedAsItsRunEnds() throws {
  let groups = ChildGroups(
    signals: SignalRecorder().signals, groupKillLimit: .milliseconds(20), endingKillLimit: .milliseconds(20))
  let told = KillCount()
  let notReaped: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }
  let child = try #require(RunningChild(groups: groups, notReaped: notReaped))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.kill()

  groups.killAll()
  child.finished()

  #expect(told.count.load(ordering: .relaxed) == 0)
  #expect(kill(sleeper, 0) == 0 && !isUnreaped(sleeper))
}

/// Kept groups can take every slot, and then no run is started; the client's ending kills them all at once, looking
/// once at each leader rather than waiting for it, as each may still run. The signals are only recorded.
@Test(.timeLimit(.minutes(1))) func keptGroupsTakeEverySlotAndTheEndingTakesThemAtOnce() throws {
  let groups = ChildGroups(
    signals: ProcessSignals(process: { _, _ in }, group: { _, _ in false }, members: { _ in 0 }),
    groupKillLimit: .milliseconds(1), endingKillLimit: .milliseconds(20))
  var sleepers: [pid_t] = []
  defer { sleepers.forEach(killAndReap) }
  for _ in 0..<ChildGroups.capacity {
    let child = try #require(RunningChild(groups: groups))
    let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
    sleepers.append(sleeper)
    child.started(sleeper)
    child.kill()
    child.finished()
  }

  let refused = RunningChild(groups: groups) == nil
  let began = ContinuousClock.now
  groups.killAll()
  let took = ContinuousClock.now - began

  #expect(refused)
  // One reap left at its limit for each, as for a parked leader, would take 64 times 50 ms.
  #expect(took < .seconds(2))
}

/// A parked group whose leader is left unreaped is told of once: the 50 ms of its reap's limit are spent once, and
/// later reserves try its reap once, telling nothing, until it is reaped and the slot let go. Here a sleeper the run
/// was told had exited on its own, though it had not, alone in its group, which the test then kills.
@Test(.timeLimit(.minutes(1))) func parkedGroupLeftUnreapedIsToldOfOnce() throws {
  let groups = ChildGroups(signals: SignalRecorder().signals, endingKillLimit: .milliseconds(20))
  let child = try #require(RunningChild(groups: groups))
  let sleeper = try spawnChild(["/bin/sleep", "30"], inGroup: 0)
  defer { killAndReap(sleeper) }
  child.started(sleeper)
  child.exited()
  child.finished()
  let told = KillCount()
  let notReaped: @Sendable () -> Void = { told.count.add(1, ordering: .relaxed) }

  for _ in 1...3 {
    let reserved = groups.reserve(notReaped: notReaped)
    if let reserved { groups.release(reserved) }
  }
  let toldBeforeTheExit = told.count.load(ordering: .relaxed)
  _ = kill(sleeper, SIGKILL)
  try #require(waitUntilExited(sleeper))
  let reserved = try #require(groups.reserve(notReaped: notReaped))
  groups.release(reserved)

  #expect(toldBeforeTheExit == 1)
  #expect(told.count.load(ordering: .relaxed) == 1)
  #expect(!isUnreaped(sleeper))
  #expect(everySlotIsFree(in: groups))
}

/// A group the ending has killed already is not parked, so that its leader is reaped by the run; nor is a slot that
/// holds no group.
@Test(.timeLimit(.minutes(1))) func onlyAHeldGroupIsParked() throws {
  let groups = ChildGroups(signals: SignalRecorder().signals)
  let killed = try #require(groups.reserve())
  let empty = try #require(groups.reserve())
  groups.hold(leaders[0], in: killed)

  groups.killAll()

  #expect(!groups.park(killed))
  #expect(!groups.park(empty))
}

/// A child lost to a wait that failed is forgotten without a signal, as it may have been reaped elsewhere and its
/// group's id may be another's; the client's ending does not signal it either.
@Test(.timeLimit(.minutes(1))) func childLostToAFailedWaitIsNeverSignaled() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let child = try #require(RunningChild(groups: groups))
  defer { child.finished() }
  child.started(leaders[0])

  child.waitFailed()
  groups.killAll()

  #expect(recorder.sent.isEmpty)
  #expect(child.isForgotten)
}

/// How a child's exit on its own and the client's ending can fall: the ending before the child's group is held,
/// after it is held, after the child has exited, or after its run is over too.
enum ExitAndEnding: CaseIterable, Sendable {
  case endingBeforeTheHold, endingBeforeTheExit, endingBeforeTheRunIsOver, endingAfterTheRun
}

/// A child's group is killed by one ending of the client, however its exit falls; the exit signals nothing, and nor
/// does a second ending, as when the client exits after a terminating signal.
@Test(.timeLimit(.minutes(1)), arguments: ExitAndEnding.allCases)
func exitAndEndingKillAGroupOnce(_ order: ExitAndEnding) throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let child = try #require(RunningChild(groups: groups))

  switch order {
  case .endingBeforeTheHold:
    groups.killAll()
    child.started(leaders[0])
    child.exited()
    child.finished()
  case .endingBeforeTheExit:
    child.started(leaders[0])
    groups.killAll()
    child.exited()
    child.finished()
  case .endingBeforeTheRunIsOver:
    child.started(leaders[0])
    child.exited()
    groups.killAll()
    child.finished()
  case .endingAfterTheRun:
    child.started(leaders[0])
    child.exited()
    child.finished()
    groups.killAll()
  }
  groups.killAll()

  #expect(recorder.sent == endingKills(of: [leaders[0]]))
}

/// A child's exit never signals a group that must not be signaled, nor reaps for it: launchd's, this process's
/// own, or one that `kill` or `waitpid` reads as every process or this process's group. A child of this process
/// that has exited, which such a reap would take, is still there to reap.
@Test(.timeLimit(.minutes(1))) func exitSignalsNoGroupThatMustNotBe() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let bystander = try spawnInThisGroup(["/usr/bin/true"])
  defer { killAndReap(bystander) }
  try #require(waitUntilExited(bystander))

  for spared in [-1, 0, 1, getpid(), getpgrp()] {
    let child = try #require(RunningChild(groups: groups))
    child.started(spared)
    child.exited()
    child.finished()
  }
  groups.killAll()

  #expect(recorder.sent.isEmpty)
  #expect(isUnreaped(bystander))
}

/// The tui's terminal is taken over so that a terminating signal kills the helpers' groups before it ends the
/// client. Only the opening is stood in for: one terminal device at most may be open in a process, and the
/// terminal's own tests open theirs meanwhile. They test that the device runs this on that signal's path.
@Test(.timeLimit(.minutes(1))) func tuiTerminalKillsTheHelpersGroupsAsTheClientEnds() throws {
  let recorder = SignalRecorder()
  let groups = ChildGroups(signals: recorder.signals)
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let opened = Mutex<(input: Int32, output: Int32, beforeEnding: @Sendable () -> Void)?>(nil)
  let open = Environment.tuiTerminal(killing: groups) { input, output, beforeEnding in
    opened.withLock { $0 = (input, output, beforeEnding) }
    return ScriptedTerminal()
  }

  _ = try open()

  let taken = try #require(opened.withLock { $0 })
  #expect(taken.input == 0 && taken.output == 1)
  #expect(recorder.sent.isEmpty)
  taken.beforeEnding()
  #expect(recorder.sent == endingKills(of: [leaders[0]]))
}

/// Of two endings at once, as two terminating signals can start, the second waits for the group the first is
/// signaling, rather than passing over it and ending the process before it is killed. It does not signal it again.
@Test(.timeLimit(.minutes(1))) func aSecondEndingWaitsForAGroupTheFirstIsSignaling() throws {
  let recorder = SignalRecorder(holdingTheFirst: true)
  // So that no thread is left waiting if the test stops early.
  defer { recorder.releaseTheFirst() }
  let groups = ChildGroups(signals: recorder.signals)
  let slot = try #require(groups.reserve())
  groups.hold(leaders[0], in: slot)
  let first = inBackground { groups.killAll() }
  try #require(recorder.firstArrived(within: .seconds(45)))

  let second = inBackground { groups.killAll() }

  #expect(second.wait(timeout: .now() + .milliseconds(100)) == .timedOut)
  recorder.releaseTheFirst()
  #expect(second.wait(timeout: .now() + .seconds(45)) == .success)
  #expect(first.wait(timeout: .now() + .seconds(45)) == .success)
  #expect(recorder.sent == endingKills(of: [leaders[0]]))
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

/// The pid a child noted in the file at `path`, once it has.
private func pid(notedIn path: String) -> pid_t? {
  (try? String(contentsOfFile: path, encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
}

/// A reading that holds a run's first look at whether its child has exited until `ready`, polled for at most 45 s.
/// A run's timeout ends it only after that look, so it never comes before the child has started what a test is
/// about: its clock starts before the spawn, and a busy Mac can take longer than the timeout to run the child at all.
private func heldUntil(_ ready: @escaping @Sendable () -> Bool) -> ChildReading {
  let first = Atomic(true)
  return ChildReading(exitGrace: ChildReading.standard.exitGrace) { _ in
    guard first.exchange(false, ordering: .relaxed) else { return }
    let deadline = ContinuousClock.now + .seconds(45)
    while !ready(), ContinuousClock.now < deadline { usleep(10_000) }
  }
}

/// A cleanup signals a noted process only while its pid is still the one noted: one noted with another start, as a
/// process that took a freed pid would have, is not signaled, nor are the members of a group noted with another
/// leader, as a group whose id is a new process's would be. One noted as it is is killed.
@Test(.timeLimit(.minutes(1))) func cleanupSignalsOnlyWhatItNoted() async throws {
  let sleeper = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  defer { killAndReap(sleeper) }
  try await waitUntilRunning(sleeper, as: "/bin/sleep", within: .seconds(45))
  let started = try #require(startTime(of: sleeper))

  NotedProcess(sleeper, started: started - 1).killIfStillIt()
  #expect(NotedProcess(sleeper, startedBy: started - 1) == nil)
  NotedGroup(id: sleeper, leaderStarted: started - 1).killMembers(startedBy: .max)
  NotedGroup(id: sleeper, leaderStarted: started).killMembers(startedBy: started - 1)
  #expect(isRunning(sleeper, as: "/bin/sleep"))

  NotedGroup(id: sleeper, leaderStarted: started).killMembers(startedBy: started)
  #expect(await eventually { !ChildProcess.hasNotExited(sleeper) })
}

/// Kills the child whose pid `pidFile` holds if a test left it running, whatever became of the test.
func killLeftover(pidFile: String) {
  for process in NotedProcess.noted(in: pidFile) where isChildOfThisProcess(process.pid) {
    process.killIfStillIt()
  }
}

/// A process a test noted, by its pid and when it started, so that a cleanup signals it only while that pid is still
/// its: once it is reaped, the pid may be another process's, even another test's.
struct NotedProcess: Equatable, Sendable {
  let pid: pid_t
  /// When it started, in microseconds since 1970.
  let started: UInt64

  /// The process `pid` is now, its start read at once, unless it started after `limit`, in microseconds since 1970,
  /// such as when its pid was noted: one started later is another that took the pid once it was free. Nil once it is
  /// gone.
  init?(_ pid: pid_t, startedBy limit: UInt64 = .max) {
    guard let started = startTime(of: pid), started <= limit else { return nil }
    self.init(pid, started: started)
  }

  /// The process `pid` was when it started at `started`, as the process that started it told.
  init(_ pid: pid_t, started: UInt64) {
    self.pid = pid
    self.started = started
  }

  /// The processes whose pids the file at `path` notes, one a line, each first on its line, as they are now. Each was
  /// noted by the process itself or by its parent once it had started, so one started after the file was last written
  /// is another that took the pid since; for a file noted to line by line, that bounds only the last line's.
  static func noted(in path: String) -> [NotedProcess] {
    var status = stat()
    guard stat(path, &status) == 0, let text = try? String(contentsOfFile: path, encoding: .utf8) else {
      return []
    }
    let written =
      UInt64(status.st_mtimespec.tv_sec) * 1_000_000 + UInt64(status.st_mtimespec.tv_nsec + 999) / 1_000
    return text.split(separator: "\n").compactMap { line in
      line.split(separator: " ").first.flatMap { pid_t($0) }.flatMap { NotedProcess($0, startedBy: written) }
    }
  }

  /// Whether the pid is still this process's.
  var isStillIt: Bool { startTime(of: pid) == started }

  /// Kills it, unless it is gone, or its pid is another process's by now.
  func killIfStillIt() {
    if isStillIt { _ = kill(pid, SIGKILL) }
  }
}

/// A process group a test noted by its id, which is its leader's pid, with when its leader started, or nil if it had
/// exited by then. While a group has a member, no other process can take its id as its pid, so a process now running
/// with that pid that is not the leader noted is in another group: the noted one is over, and its id another's.
struct NotedGroup: Sendable {
  let id: pid_t
  let leaderStarted: UInt64?

  /// Whether the id is still the noted group's.
  var isStillIt: Bool {
    let owner = startTime(of: id)
    return owner == nil || owner == leaderStarted
  }

  /// Its members now that started by `limit`, as ``NotedProcess/init(_:startedBy:)`` reads them; none once its id
  /// is another's.
  func members(startedBy limit: UInt64) -> [NotedProcess] {
    guard isStillIt else { return [] }
    return groupMembers(id).compactMap { NotedProcess($0, startedBy: limit) }
  }

  /// Kills each of its members that started by `limit` and is still running, unless its id is another's by now.
  func killMembers(startedBy limit: UInt64) {
    for member in members(startedBy: limit) { member.killIfStillIt() }
  }
}

/// When the system says `pid` started, in microseconds since 1970; nil once it is gone, or a zombie.
func startTime(of pid: pid_t) -> UInt64? {
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
  return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
}

/// The time now, in microseconds since 1970, as process start times are told.
func microsecondsSince1970() -> UInt64 {
  var now = timeval()
  gettimeofday(&now, nil)
  return UInt64(now.tv_sec) * 1_000_000 + UInt64(now.tv_usec)
}

/// Whether `pid` is a child of this process, as a child a test had `ChildProcess` start is, so that the test may
/// kill it. Not its path: `/bin/sh` runs as the shell it selects, such as `/bin/bash`.
func isChildOfThisProcess(_ pid: pid_t) -> Bool { isChild(of: getpid(), pid) }

/// Whether `pid` is a child of `parent` now.
private func isChild(of parent: pid_t, _ pid: pid_t) -> Bool {
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
  return pid_t(info.pbi_ppid) == parent
}

/// Whether `pid`, a child of this process, has exited and is not yet reaped. It is not reaped here. The system's
/// wait for exits reports a child that is only stopped too, which has not exited.
private func isUnreaped(_ pid: pid_t) -> Bool {
  var info = siginfo_t()
  return waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0 && reportsAnExit(info, of: pid)
}

/// Whether `pid`, a child of this process, has exited, reaped since or not: neither running nor only stopped.
private func hasExited(_ pid: pid_t) -> Bool {
  var info = siginfo_t()
  guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0 else { return errno == ECHILD }
  return reportsAnExit(info, of: pid)
}

/// Whether `info`, from a wait for `pid`, tells of its exit, not of a stop.
private func reportsAnExit(_ info: siginfo_t, of pid: pid_t) -> Bool {
  info.si_pid == pid && [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(info.si_code)
}

/// Waits, blocking, until `pid`, a child of this process, has exited, without reaping it: at most 45 s. Whether it
/// has.
private func waitUntilExited(_ pid: pid_t) -> Bool {
  let deadline = ContinuousClock.now + .seconds(45)
  while !isUnreaped(pid), ContinuousClock.now < deadline { usleep(1_000) }
  return isUnreaped(pid)
}

/// Waits until `pid`, once a child of this process, has been reaped, as by the sweep: at most 45 s. Whether it has.
@discardableResult
private func waitUntilReaped(_ pid: pid_t) -> Bool {
  func reaped() -> Bool {
    var info = siginfo_t()
    return waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) != 0 && errno == ECHILD
  }
  let deadline = ContinuousClock.now + .seconds(45)
  while !reaped(), ContinuousClock.now < deadline { usleep(1_000) }
  return reaped()
}

/// The processes in process group `group` now, as the system lists them.
func groupMembers(_ group: pid_t) -> [pid_t] {
  var pids = [pid_t](repeating: 0, count: 256)
  let count = pids.withUnsafeMutableBytes { proc_listpgrppids(group, $0.baseAddress, Int32($0.count)) }
  return count > 0 ? Array(pids[..<min(Int(count), pids.count)]) : []
}

/// Whether `pid` is a `program` that a test started and may kill: a pid is checked before it is killed, since once
/// reaped it may be another process's.
func isRunning(_ pid: pid_t, as program: String) -> Bool { programPath(of: pid) == program }

/// Waits until `pid` runs `program`, failing the test, with what it runs instead, if it does not within `limit`. A
/// shell's `$!` is the pid of a fork that runs the shell, and joins a job's own group, until it execs the command,
/// so a check made on that pid at once can come before it does.
func waitUntilRunning(_ pid: pid_t, as program: String, within limit: Duration) async throws {
  let deadline = ContinuousClock.now + limit
  while !isRunning(pid, as: program), ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(5))
  }
  try #require(
    isRunning(pid, as: program),
    "\(pid) runs \(programPath(of: pid) ?? "nothing"), not \(program), after \(limit)")
}

/// Whether `pid` runs `program`, waiting up to `limit` while it runs another, as a fork does until it execs: so that
/// a cleanup also kills what a test that failed early noted before its exec. A pid that is gone is not waited for.
func isRunning(_ pid: pid_t, as program: String, waitingForItsExec limit: Duration) -> Bool {
  let deadline = ContinuousClock.now + limit
  while let path = programPath(of: pid), path != program, ContinuousClock.now < deadline { usleep(5_000) }
  return isRunning(pid, as: program)
}

/// The path of the program `pid` runs, or nil once it is gone.
private func programPath(of pid: pid_t) -> String? {
  var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
  let length = proc_pidpath(pid, &path, UInt32(path.count))
  guard length > 0 else { return nil }
  return String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// A shell to run as a child, with what it starts, in a temporary directory. It notes its pid and starts a
/// grandchild shell, which notes its own and starts a sleeper; the grandchild notes the sleeper's pid. Every sleep
/// is longer than a test's limit, so that a test resumed late still finds running what nothing killed. All three hold the child's output open. By default the child waits for the grandchild, and the
/// grandchild waits for the sleeper and then writes `finished`. One `leavingTheSleeper` has the grandchild exit at
/// once, so that the sleeper's parent is gone, while the child sleeps with its output closed; that sleeper ignores
/// SIGHUP, as a process that detached itself would, so that the hangup the system sends a
/// group orphaned while it is stopped does not end it. One `sleeperInAGroupOfItsOwn` has the grandchild start the
/// sleeper through `cerebryte-own-group`, which puts it in a process group of its own as it execs. One `thenPrinting` has the child, once the sleeper is left, print that and exit rather than
/// sleep, as a helper that answers does; it is for one `leavingTheSleeper`.
private final class ForkingChild {
  let directory: TemporaryDirectory
  let arguments: [String]
  private let leavingTheSleeper: Bool
  private let sleeperInAGroupOfItsOwn: Bool

  init(
    leavingTheSleeper: Bool = false, sleeperInAGroupOfItsOwn: Bool = false,
    thenPrinting output: String? = nil
  ) throws {
    directory = try TemporaryDirectory()
    self.leavingTheSleeper = leavingTheSleeper
    self.sleeperInAGroupOfItsOwn = sleeperInAGroupOfItsOwn
    let grandchild = directory.file("grandchild.sh")
    let ownGroup =
      try sleeperInAGroupOfItsOwn ? "'\(LaunchedExecutable.path(of: "cerebryte-own-group"))' " : ""
    let script = """
      \(leavingTheSleeper ? "trap '' HUP" : "")
      /bin/echo $$ > '\(directory.file("grandchild"))'
      \(ownGroup)/bin/sleep 120 &
      /bin/echo $! > '\(directory.file("sleeper"))'
      \(leavingTheSleeper ? "exit 0" : "wait")
      /bin/echo done > '\(directory.file("finished"))'

      """
    try Data(script.utf8).write(to: URL(fileURLWithPath: grandchild))
    let noted = "/bin/echo $$ > '\(directory.file("child"))'"
    let ending = output.map { "/usr/bin/printf '%s' '\($0)'" } ?? "/bin/sleep 120 >/dev/null 2>&1"
    arguments = [
      "-c",
      leavingTheSleeper
        ? "\(noted); /bin/sh '\(grandchild)'; \(ending)"
        : "\(noted); /bin/sh '\(grandchild)' & wait",
    ]
  }

  var finished: String { directory.file("finished") }

  /// Whether all three have noted their pids and the sleeper runs `/bin/sleep`, in a group of its own if it is to be,
  /// with the grandchild exited if it is to leave the sleeper: a look a run's reading can take on its own thread.
  var hasStarted: @Sendable () -> Bool {
    let files = ["child", "grandchild", "sleeper"].map { directory.file($0) }
    let (leaving, ownGroup) = (leavingTheSleeper, sleeperInAGroupOfItsOwn)
    return {
      let pids = files.compactMap {
        (try? String(contentsOfFile: $0, encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
      }
      guard pids.count == 3, isRunning(pids[2], as: "/bin/sleep") else { return false }
      return (!ownGroup || getpgid(pids[2]) == pids[2]) && (!leaving || !ChildProcess.hasNotExited(pids[1]))
    }
  }

  /// The three pids, once all are noted.
  var pids: (child: pid_t, grandchild: pid_t, sleeper: pid_t)? {
    guard let child = pid(in: "child"), let grandchild = pid(in: "grandchild"),
      let sleeper = pid(in: "sleeper")
    else { return nil }
    return (child, grandchild, sleeper)
  }

  /// The three pids, waiting for them to be noted and for the sleeper to run `/bin/sleep`, by when one
  /// `sleeperInAGroupOfItsOwn` is in it.
  func started(within limit: Duration) async throws -> (child: pid_t, grandchild: pid_t, sleeper: pid_t) {
    let deadline = ContinuousClock.now + limit
    while pids == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    let pids = try #require(pids)
    try await waitUntilRunning(pids.sleeper, as: "/bin/sleep", within: deadline - .now)
    if sleeperInAGroupOfItsOwn {
      try #require(
        getpgid(pids.sleeper) == pids.sleeper, "sleeper \(pids.sleeper) in group \(getpgid(pids.sleeper))")
    }
    return pids
  }

  /// Kills the sleeper if a test left it running, still in the group it was started in, and what is left in the
  /// child's group, whatever became of the test: the shells above the sleeper then end on their own, but the child's
  /// own sleep, in one leaving the sleeper, outlives a kill that failed.
  func killLeftovers() {
    guard let child = pid(in: "child") else { return }
    if let sleeper = NotedProcess.noted(in: directory.file("sleeper")).first {
      let group = sleeperInAGroupOfItsOwn ? sleeper.pid : child
      if isRunning(sleeper.pid, as: "/bin/sleep", waitingForItsExec: .seconds(5)),
        getpgid(sleeper.pid) == group
      {
        sleeper.killIfStillIt()
      }
    }
    NotedGroup(id: child, leaderStarted: NotedProcess.noted(in: directory.file("child")).first?.started)
      .killMembers(startedBy: microsecondsSince1970())
  }

  private func pid(in name: String) -> pid_t? {
    (try? String(contentsOfFile: directory.file(name), encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
  }
}

/// Starts `arguments` in this process's process group, as `ChildProcess` never does, with nothing open but
/// `/dev/null` and no signal blocked.
private func spawnInThisGroup(_ arguments: [String]) throws -> pid_t {
  try spawnChild(arguments, inGroup: nil)
}

/// Starts `arguments` as a child of this process in process group `group`, a group of its own when 0, or in this
/// process's when nil, with nothing open but `/dev/null` and no signal blocked.
func spawnChild(_ arguments: [String], inGroup group: pid_t?) throws -> pid_t {
  var actions: posix_spawn_file_actions_t?
  try #require(posix_spawn_file_actions_init(&actions) == 0)
  defer { posix_spawn_file_actions_destroy(&actions) }
  for (descriptor, mode) in [(STDIN_FILENO, O_RDONLY), (STDOUT_FILENO, O_WRONLY), (STDERR_FILENO, O_WRONLY)] {
    try #require(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", mode, 0) == 0)
  }
  var attributes: posix_spawnattr_t?
  try #require(posix_spawnattr_init(&attributes) == 0)
  defer { posix_spawnattr_destroy(&attributes) }
  // No signal blocked, as the test's thread may block some.
  var unblocked = sigset_t()
  sigemptyset(&unblocked)
  try #require(posix_spawnattr_setsigmask(&attributes, &unblocked) == 0)
  var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
  if let group {
    try #require(posix_spawnattr_setpgroup(&attributes, group) == 0)
    flags |= POSIX_SPAWN_SETPGROUP
  }
  try #require(posix_spawnattr_setflags(&attributes, Int16(flags)) == 0)
  let argv = arguments.map { strdup($0) } + [nil]
  defer { argv.forEach { free($0) } }
  var pid = pid_t()
  try #require(posix_spawn(&pid, arguments[0], &actions, &attributes, argv, environ) == 0)
  return pid
}

/// Kills and reaps a child of this process's that the test has not reaped.
func killAndReap(_ pid: pid_t) {
  var status: Int32 = 0
  guard waitpid(pid, &status, WNOHANG) == 0 else { return }
  _ = kill(pid, SIGKILL)
  _ = waitpid(pid, &status, 0)
}

/// Whether `pid` is stopped now.
func isStopped(_ pid: pid_t) -> Bool {
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == SSTOP
}

/// Looks, on a thread of its own and in a tight loop, for a stopped process among `pids`, until `finish`.
private final class StopWatcher: Sendable {
  private let watching = Atomic(true)
  private let looks = Atomic(0)
  private let stopped = Mutex<Set<pid_t>>([])
  private let done = DispatchSemaphore(value: 0)

  init(watching pids: [pid_t]) {
    Thread.detachNewThread { [self] in
      while watching.load(ordering: .acquiring) {
        let found = pids.filter(isStopped)
        stopped.withLock { $0.formUnion(found) }
        looks.add(1, ordering: .releasing)
      }
      done.signal()
    }
  }

  /// Whether the watcher has looked once, polled for at most `limit`.
  func started(within limit: Duration) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while looks.load(ordering: .acquiring) == 0, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(1))
    }
    return looks.load(ordering: .acquiring) > 0
  }

  /// Ends the watch after a few more looks, and gives the stopped processes it saw.
  func finish() -> Set<pid_t> {
    let seen = looks.load(ordering: .acquiring)
    while looks.load(ordering: .acquiring) < seen + 3 { usleep(1_000) }
    watching.store(false, ordering: .releasing)
    done.wait()
    return stopped.withLock { $0 }
  }
}

/// The signals a kill sends, in order, sent on to the system only when `forwarding`, or once `startForwarding` has
/// been called. One `holdingTheFirst` holds the first signal until `releaseTheFirst`, as a signal under way.
private final class SignalRecorder: Sendable {
  enum Sent: Equatable {
    case process(pid_t, Int32)
    case group(pid_t, Int32)

    var number: Int32 {
      switch self {
      case .process(_, let number), .group(_, let number): number
      }
    }
  }

  private let record = Mutex<[Sent]>([])
  private let forwarding: Atomic<Bool>
  private let holding: Bool
  private let first = Atomic(true)
  private let arrived = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  init(forwarding: Bool = false, holdingTheFirst: Bool = false) {
    self.forwarding = Atomic(forwarding)
    holding = holdingTheFirst
  }

  /// Sends every signal from now on to the system.
  func startForwarding() { forwarding.store(true, ordering: .sequentiallyConsistent) }

  var signals: ProcessSignals {
    ProcessSignals(
      process: { [self] in _ = note(.process($0, $1)) }, group: { [self] in note(.group($0, $1)) })
  }

  var sent: [Sent] { record.withLock { $0 } }

  func firstArrived(within limit: Duration) -> Bool {
    arrived.wait(timeout: .now() + .milliseconds(Int(limit / .milliseconds(1)))) == .success
  }

  func releaseTheFirst() { released.signal() }

  /// Records `signal`, and sends it on when forwarding: whether it reached a process, which one only recorded
  /// never does.
  private func note(_ signal: Sent) -> Bool {
    record.withLock { $0.append(signal) }
    if holding, first.exchange(false, ordering: .acquiringAndReleasing) {
      arrived.signal()
      released.wait()
    }
    guard forwarding.load(ordering: .sequentiallyConsistent) else { return false }
    return switch signal {
    case .process(let pid, let number): kill(pid, number) == 0
    case .group(let group, let number): killpg(group, number) == 0
    }
  }
}

/// Has the process's first exit handler, the last to run, write that it ran on standard output.
private func tellWhenTheExitHandlersRan() {
  _ = atexit {
    let ran = Array("\nexit handlers ran\n".utf8)
    _ = write(STDOUT_FILENO, ran, ran.count)
  }
}

/// Makes standard error a pipe that nothing reads, filled so that it takes no more, and gives its flags.
private func fillAPipeOntoStandardError() throws -> Int32 {
  var ends: [Int32] = [0, 0]
  try #require(pipe(&ends) == 0)
  let flags = fcntl(ends[1], F_GETFL)
  try #require(flags != -1 && fcntl(ends[1], F_SETFL, flags | O_NONBLOCK) != -1)
  // In large writes, then one byte at a time, as a write too large for the room left takes none of it.
  for size in [4096, 1] {
    let chunk = [UInt8](repeating: 0x2E, count: size)
    while write(ends[1], chunk, chunk.count) > 0 {}
  }
  try #require(errno == EAGAIN)
  try #require(fcntl(ends[1], F_SETFL, flags) != -1 && dup2(ends[1], STDERR_FILENO) != -1)
  return fcntl(STDERR_FILENO, F_GETFL)
}

/// What one ending sends groups with nothing left in them, as a kill only recorded finds: the two rounds that find
/// nothing left.
private func endingKills(of groups: [pid_t]) -> [SignalRecorder.Sent] {
  Array(repeating: groups.map { .group($0, SIGKILL) }, count: 2).flatMap { $0 }
}

/// The client of the tests of an exit handler's ending that a signal is sent during: with a terminal open on a
/// pseudo-terminal, as the TUI's is, it holds the group of a sleeper of its own, and one whose kills reach nothing
/// while two members are counted in it, tells the sleeper on its standard output, then ends as its exit handler
/// does. As the first kill of the second group is sent, it lets go of the terminal if `lettingGo`, then sends
/// itself SIGINT. Its pseudo-terminal's master is closed before it exits, so that nothing waits on what the terminal
/// was sent.
private func endAtExitSignalingItself(lettingGoOfTheTerminal lettingGo: Bool) throws -> Never {
  var master: Int32 = -1
  var slave: Int32 = -1
  try #require(openpty(&master, &slave, nil, nil, nil) == 0)
  let sleeper = try spawnChild(["/bin/sleep", "120"], inGroup: 0)
  let terminal = HeldTerminal()
  let kills = KillCount()
  let groups = ChildGroups.ofTheClient(
    signals: ProcessSignals(
      process: { _ = kill($0, $1) },
      group: { group, signal in
        guard group == leaders[0] else { return killpg(group, signal) == 0 }
        if kills.count.add(1, ordering: .relaxed).newValue == 1 {
          if lettingGo { terminal.device.withLock { $0 = nil } }
          _ = kill(getpid(), SIGINT)
        }
        return false
      },
      members: { $0 == leaders[0] ? 2 : ChildProcess.runningMembers(of: $0) }))
  try terminal.open(on: slave) { groups.killAll() }
  for leader in [sleeper, leaders[0]] {
    guard let slot = groups.reserve() else { exit(EXIT_FAILURE) }
    groups.hold(leader, in: slot)
  }
  let started = try #require(startTime(of: sleeper))
  try FileHandle.standardOutput.write(contentsOf: Data("\nsleeper \(sleeper) \(started)\n".utf8))

  tellingHowLongItTook { ChildGroups.endAtExit(groups) }
  close(master)
  exit(EXIT_SUCCESS)
}

/// Expects the client of ``endAtExitSignalingItself(lettingGoOfTheTerminal:)`` to have warned of the two members it
/// counted, once its ending had gone on for its whole limit, and its sleeper's group to be empty, killing the sleeper
/// if it is not.
private func expectEndedAtExit(_ client: ExitTest.Result) async throws {
  let told = String(decoding: client.standardOutputContent, as: UTF8.self)
    .firstMatch(of: /\nsleeper (\d+) (\d+)\n/)
  let sleeper = try #require(told.flatMap { pid_t($0.1) })
  let noted = try #require(told.flatMap { UInt64($0.2) }.map { NotedProcess(sleeper, started: $0) })
  // Only the sleeper, if its pid is still its: the client's ending reaped it, so the pid may be another's by now.
  defer { if isRunning(sleeper, as: "/bin/sleep") { noted.killIfStillIt() } }

  #expect(
    String(decoding: client.standardErrorContent, as: UTF8.self).contains(
      "warning tui_quit_left_running members=2\n"))
  try expectEndingTookTheWholeLimit(client)
  #expect(await eventually { groupMembers(sleeper).isEmpty })
}

/// A terminal held only here, so that a test can let go of it from a kill.
private final class HeldTerminal: Sendable {
  let device = Mutex<StandardTerminalDevice?>(nil)

  func open(on descriptor: Int32, beforeEnding: @escaping @Sendable () -> Void) throws {
    let opened = try StandardTerminalDevice.open(
      input: descriptor, output: descriptor, beforeEnding: beforeEnding)
    device.withLock { $0 = opened }
  }
}

/// Signals that are never sent, each to a group counted in `kills` and taken to have reached a process.
private func reachingEveryTime(_ kills: KillCount) -> ProcessSignals {
  ProcessSignals(
    process: { _, _ in },
    group: { _, _ in
      kills.count.add(1, ordering: .relaxed)
      return true
    })
}

private final class KillCount: Sendable {
  let count = Atomic(0)
}

/// A clock of a test's own for the ending's limit, which each of the ending's pauses moves on by `step`, and each of
/// its back-offs by `backOff`, `step` unless given, counting each.
private final class SteppedClock: Sendable {
  private let elapsed = Mutex(Duration.zero)
  private let step: Duration
  private let backOffStep: Duration
  let pauses = Atomic(0)
  let backOffs = Atomic(0)

  init(step: Duration, backOff: Duration? = nil) {
    self.step = step
    backOffStep = backOff ?? step
  }

  var now: Duration { elapsed.withLock { $0 } }

  var timer: KillTimer {
    KillTimer(
      now: { [self] in now },
      pause: { [self] in
        pauses.add(1, ordering: .relaxed)
        advance(by: step)
      },
      backOff: { [self] in
        backOffs.add(1, ordering: .relaxed)
        advance(by: backOffStep)
      })
  }

  func advance(by duration: Duration) { elapsed.withLock { $0 += duration } }
}

/// Runs `body` on a thread of its own, and gives what is signaled once it returns.
private func inBackground(_ body: @escaping @Sendable () -> Void) -> DispatchSemaphore {
  let done = DispatchSemaphore(value: 0)
  Thread.detachNewThread {
    body()
    done.signal()
  }
  return done
}

/// What the sweep told of the groups a test handed it.
private final class SweepOutcomes: Sendable {
  private let outcomes = Mutex<(left: [Int], finished: Int)>(([], 0))
  private let told = DispatchSemaphore(value: 0)

  var left: [Int] { outcomes.withLock { $0.left } }
  var finished: Int { outcomes.withLock { $0.finished } }

  var leftRunning: @Sendable (Int) -> Void {
    { [self] members in
      outcomes.withLock { $0.left.append(members) }
      told.signal()
    }
  }

  var finishedOff: @Sendable () -> Void {
    { [self] in
      outcomes.withLock { $0.finished += 1 }
      told.signal()
    }
  }

  /// Whether the sweep told of a group within `limit`.
  func arrived(within limit: Duration) -> Bool {
    told.wait(timeout: .now() + .nanoseconds(Int(limit / .nanoseconds(1)))) == .success
  }
}

/// Holds the first kill sent through it until the test opens it, telling the test once that kill has arrived.
private final class KillGate: Sendable {
  private let first = Atomic(true)
  private let arrived = DispatchSemaphore(value: 0)
  private let opened = DispatchSemaphore(value: 0)
  private let isOpen = Atomic(false)

  /// Whether this was the first kill, which waits for the gate to open.
  func passThroughOnce() -> Bool {
    guard first.exchange(false, ordering: .sequentiallyConsistent) else { return false }
    arrived.signal()
    opened.wait()
    return true
  }

  func reached(within limit: Duration) -> Bool {
    arrived.wait(timeout: .now() + .nanoseconds(Int(limit / .nanoseconds(1)))) == .success
  }

  /// Opens the gate, once.
  func open() {
    if !isOpen.exchange(true, ordering: .sequentiallyConsistent) { opened.signal() }
  }
}

/// Whether every slot of `groups` can be reserved, as when none holds a group; each is given back.
private func everySlotIsFree(in groups: ChildGroups) -> Bool {
  let reserved = (0..<ChildGroups.capacity).compactMap { _ in groups.reserve() }
  reserved.forEach(groups.release)
  return reserved.count == ChildGroups.capacity
}
