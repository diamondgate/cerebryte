import CerebryteTerminal
import Darwin
import Foundation
import Logging
import Synchronization

/// Why a child process gave no answer. It holds nothing the child printed.
enum ChildProcessFailure: Error, Equatable, CustomStringConvertible {
  /// Making the pipe or spawning failed with this error number.
  case cannotStart(Int32)
  /// The child had not exited by the deadline, and was killed.
  case timedOut
  /// The child printed more than ``ChildProcess/outputLimit`` bytes, and was killed.
  case outputTooLong
  /// Reading its output failed with this error number, and it was killed; or waiting for it failed, and it was left
  /// alone, as its pid may name another process by then.
  case cannotRead(Int32)
  /// The task running it was canceled, and it was killed.
  case canceled

  var description: String {
    switch self {
    case .cannotStart(let number): "child_process_failed: cannot start (errno \(number))"
    case .timedOut: "child_process_timed_out"
    case .outputTooLong: "child_process_failed: output over \(ChildProcess.outputLimit) bytes"
    case .cannotRead(let number): "child_process_failed: cannot read its output (errno \(number))"
    case .canceled: "child_process_canceled"
    }
  }
}

/// Runs a program and gives back its exit status and standard output, as a helper such as `ant` is run: with no
/// shell, no standard input, standard error discarded, and only the descriptors it is given.
enum ChildProcess {
  /// The most standard output kept, in bytes.
  static let outputLimit = 64 * 1024
  /// How long a read waits before looking again whether its run was canceled, or its child has exited.
  private static let cancelCheckInterval = Duration.milliseconds(50)
  /// How long a run's kill of its child's group goes on being repeated while it still reaches a process, or finds
  /// one left, unless a test says otherwise: far longer than a killed process takes to exit, or a fork under way as
  /// it was killed to finish, on a Mac that is not too busy, and short enough not to hold up a cancel for long. Only
  /// a process that does not die, cannot be signaled, or forks again each time a kill reaches it, keeps the kills
  /// going that long. The client's ending has a limit of its own (``ChildGroups/standardEndingKillLimit``).
  static let standardGroupKillLimit = Duration.milliseconds(500)
  /// How many rounds in a row the kill of a child's group must reach nothing, and find nothing left, before it
  /// ends: one more than the round in which a fork's new process can join the group unseen
  /// (``killedUntilEmpty(signals:timer:until:eachGroup:)``).
  private static let quietRoundsToEnd = 2
  /// How many rounds in a row a kill may reach nothing while members are left, as another user's process is, before
  /// the rounds are spaced out by ``KillTimer/backOff``: past a few, such a member is not one a fork left unseen,
  /// and counting it back to back would only keep the system's process list busy until the limit.
  private static let unreachedRoundsBeforeBackOff = 3

  /// Runs the program at `path` with `arguments`, in `environment` less what a child is never given (``scrubbed``),
  /// until it exits or `timeout` passes. SIGINT, SIGTERM and SIGHUP are reset to their default action and no
  /// signal is blocked in the child, whatever this process ignores or blocks. The status is the exit code, or 128
  /// plus the signal that ended it. A child still running at the deadline, or printing more than ``outputLimit``,
  /// is killed and reaped, and so is one whose task is canceled, at once.
  ///
  /// The child leads a process group of its own, so that stopping it to kill it never stops a process in this
  /// process's group. It is not the terminal's foreground group: a Ctrl-C or a closed terminal does not reach
  /// it, and reading the terminal would stop it until the deadline. Its group is held in `groups` while it
  /// runs, for the client to kill as it ends (``ChildGroups/killAll()``); with every slot taken, by children
  /// running or by groups still holding what an exited child left, or once the client is ending, no child is
  /// started. Killing it kills what it started too: its group, and what left the group, found by following the
  /// process tree down from it (``killTree(from:maximumPasses:signals:groupKillLimit:)``). A kill that leaves a
  /// process running in the group is told to `leftRunning`, with how many are left. Once a child it killed has
  /// exited, and before it is reaped, its group is killed again. A child that exits on its own is left unreaped,
  /// and its group held, so that what it left in the group runs until the client ends and kills it, unless nothing
  /// is left in it before then. A process that has left both its tree and its group, such as one in a group or
  /// session of its own whose parent had exited already, is never found. Such a process may hold the child's output
  /// open, so the output is not read past a kill, nor for more than ``ChildReading/exitGrace`` once the child has
  /// exited: `outputHeld` says the output was still open when that ended the read.
  static func run(
    _ path: String, _ arguments: [String], environment: [String: String], timeout: Duration,
    groups: ChildGroups = .running, reading: ChildReading = .standard,
    leftRunning: @escaping @Sendable (Int) -> Void = { _ in }
  ) async throws(ChildProcessFailure) -> (status: Int32, stdout: Data, outputHeld: Bool) {
    let given = scrubbed(environment)
    guard let child = RunningChild(groups: groups, leftRunning: leftRunning) else {
      throw .cannotStart(EAGAIN)
    }
    defer { child.finished() }
    let ran = await withTaskCancellationHandler {
      // Spawning, reading and waiting block.
      await Blocking.run {
        () -> Result<(status: Int32, stdout: Data, outputHeld: Bool), ChildProcessFailure> in
        Result { () throws(ChildProcessFailure) in
          try runNow(
            path, arguments, environment: given, deadline: .now.advanced(by: timeout), child: child,
            reading: reading)
        }
      }
    } onCancel: {
      child.cancel()
    }
    guard !child.isCanceled else { throw .canceled }
    return try ran.get()
  }

  /// `environment` without the provider's key and token, which a helper would answer from or pass on, and
  /// without the client's own `CEREBRYTE_` settings.
  static func scrubbed(_ environment: [String: String]) -> [String: String] {
    environment.filter { name, _ in
      name != "ANTHROPIC_API_KEY" && name != "ANTHROPIC_AUTH_TOKEN" && !name.hasPrefix("CEREBRYTE_")
    }
  }

  private static func runNow(
    _ path: String, _ arguments: [String], environment: [String: String], deadline: ContinuousClock.Instant,
    child: RunningChild, reading: ChildReading
  ) throws(ChildProcessFailure) -> (status: Int32, stdout: Data, outputHeld: Bool) {
    guard !child.isCanceled else { throw .canceled }
    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { throw .cannotStart(errno) }
    let (readEnd, writeEnd) = (ends[0], ends[1])
    // So that no program another spawn starts keeps the pipe. Not set atomically with the pipe, as macOS has no
    // `pipe2`, but a spawn of ours passes nothing it did not name, by POSIX_SPAWN_CLOEXEC_DEFAULT. Only another
    // kind of spawn could pass the pipe on, and then the deadline still ends the wait. Whatever the flags, a child
    // being spawned has a copy of the write end until it execs, so the output can stay open a few milliseconds
    // past this child's exit, which the grace for reading it covers.
    _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
    defer { close(readEnd) }
    let spawned = spawn(path, arguments, environment: environment, output: writeEnd)
    close(writeEnd)
    let pid = try spawned.get()
    child.started(pid)
    let read: (output: Data, status: Int32?, held: Bool)
    do {
      read = try self.read(readEnd, of: pid, until: deadline, child, reading)
    } catch {
      killAndReap(pid, child)
      throw error
    }
    if let status = read.status { return (status, read.output, read.held) }
    return (try exitStatus(of: pid, child, by: deadline), read.output, false)
  }

  private static func spawn(
    _ path: String, _ arguments: [String], environment: [String: String], output: Int32
  ) -> Result<pid_t, ChildProcessFailure> {
    var actions: posix_spawn_file_actions_t?
    let initialized = posix_spawn_file_actions_init(&actions)
    guard initialized == 0 else { return .failure(.cannotStart(initialized)) }
    defer { posix_spawn_file_actions_destroy(&actions) }
    let prepared = [
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
      posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO),
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0),
    ]
    if let failed = prepared.first(where: { $0 != 0 }) { return .failure(.cannotStart(failed)) }

    let argv = ([path] + arguments).map { strdup($0) } + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + envp).forEach { free($0) } }
    return withAttributes { attributes in
      var pid = pid_t()
      let spawned = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
      return spawned == 0 ? .success(pid) : .failure(.cannotStart(spawned))
    }.flatMap { $0 }
  }

  /// Gives `body` the attributes every child is spawned with: SIGINT, SIGTERM and SIGHUP at their default action
  /// and no signal blocked, whatever this process ignores or blocks, no descriptor but the three it is given, and a
  /// process group of its own, whose id is its pid.
  static func withAttributes<Value>(
    _ body: (inout posix_spawnattr_t?) -> Value
  ) -> Result<Value, ChildProcessFailure> {
    var attributes: posix_spawnattr_t?
    let initialized = posix_spawnattr_init(&attributes)
    guard initialized == 0 else { return .failure(.cannotStart(initialized)) }
    defer { posix_spawnattr_destroy(&attributes) }
    var defaults = sigset_t()
    sigemptyset(&defaults)
    for number in [SIGINT, SIGTERM, SIGHUP] { sigaddset(&defaults, number) }
    var unblocked = sigset_t()
    sigemptyset(&unblocked)
    let flags =
      POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP
    let prepared = [
      posix_spawnattr_setsigdefault(&attributes, &defaults),
      posix_spawnattr_setsigmask(&attributes, &unblocked),
      posix_spawnattr_setpgroup(&attributes, 0),
      posix_spawnattr_setflags(&attributes, Int16(flags)),
    ]
    if let failed = prepared.first(where: { $0 != 0 }) { return .failure(.cannotStart(failed)) }
    return .success(body(&attributes))
  }

  /// Everything the child `pid` writes until its output is closed, with its status if it has exited and been reaped
  /// by then. Once it has, the read ends too when nothing more is there after ``ChildReading/exitGrace``, or the
  /// deadline if that comes first, as a process it left may hold the output open: `held` says that is how it ended.
  /// It throws at the deadline while the child runs, past the limit, once the run is canceled, or when a wait for
  /// the child fails.
  private static func read(
    _ descriptor: Int32, of pid: pid_t, until deadline: ContinuousClock.Instant, _ child: RunningChild,
    _ reading: ChildReading
  ) throws(ChildProcessFailure) -> (output: Data, status: Int32?, held: Bool) {
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    var status: Int32?
    var end = deadline
    while true {
      guard !child.isCanceled else { throw .canceled }
      // Before the deadline is looked at, so that a child seen to exit only after a stall is not taken as timed out.
      if status == nil {
        reading.beforeExitCheck(pid)
        if let exited = try reaped(pid, child, waiting: false) {
          status = exited
          end = min(.now + reading.exitGrace, deadline)
        }
      }
      let left = end - .now
      guard status != nil || left > .zero else { throw .timedOut }
      let wait = max(.zero, min(left, cancelCheckInterval))
      var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      let polled = poll(&ready, 1, Int32((wait / .milliseconds(1)).rounded(.up)))
      if polled < 0 {
        guard errno == EINTR else { throw .cannotRead(errno) }
        continue
      }
      // Only once nothing is there to read, so that what the child printed is all read, however late this looks.
      guard polled > 0 else {
        if status != nil, left <= .zero { return (output, status, true) }
        continue
      }
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count < 0 {
        guard errno == EINTR || errno == EAGAIN else { throw .cannotRead(errno) }
        continue
      }
      guard count > 0 else { return (output, status, false) }
      output.append(contentsOf: buffer[..<count])
      guard output.count <= outputLimit else { throw .outputTooLong }
    }
  }

  /// The child's status once it exits; one that closed its output but is still running at the deadline is killed.
  private static func exitStatus(of pid: pid_t, _ child: RunningChild, by deadline: ContinuousClock.Instant)
    throws(ChildProcessFailure) -> Int32
  {
    do throws(ChildProcessFailure) {
      while true {
        if let status = try reaped(pid, child, waiting: false) { return status }
        guard ContinuousClock.now < deadline else { throw .timedOut }
        usleep(5_000)
      }
    } catch {
      // A wait that failed leaves the child's pid unknown, as one reaped elsewhere may be another process's now.
      if error == .timedOut { killAndReap(pid, child) }
      throw error
    }
  }

  /// Kills the child and reaps it, unless it is reaped already or a wait for it failed: its pid may be another
  /// process's then, even another child's, whose wait this would take.
  private static func killAndReap(_ pid: pid_t, _ child: RunningChild) {
    guard !child.isForgotten else { return }
    child.kill()
    _ = try? reaped(pid, child, waiting: true)
  }

  /// The status of a child that has exited; nil while it runs, unless `waiting`. It is forgotten as it is seen to
  /// exit, so that a cancel never signals its pid. One the run killed is reaped now, once its group is killed again.
  /// One that exited on its own is left unreaped, so that its group's id can be no other's, for the client's ending
  /// to kill what it left in its group (``RunningChild/finished()``). A wait that fails forgets it too, without a
  /// signal, as it may have been reaped elsewhere.
  private static func reaped(_ pid: pid_t, _ child: RunningChild, waiting: Bool) throws(ChildProcessFailure)
    -> Int32?
  {
    var info = siginfo_t()
    let options = WEXITED | WNOWAIT | (waiting ? 0 : WNOHANG)
    while waitid(P_PID, id_t(pid), &info, options) != 0 {
      guard errno == EINTR else { throw forgotten(child, after: errno) }
    }
    guard info.si_pid == pid else { return nil }
    let status = decoded(info)
    guard child.exited() else { return status }
    var ignored: Int32 = 0
    while waitpid(pid, &ignored, 0) < 0 {
      guard errno == EINTR else { throw forgotten(child, after: errno) }
    }
    return status
  }

  /// Reaps `leader`, a child of this process that has been seen to exit, unless it is one no child can be. The wait
  /// blocks, and so returns as soon as the system lets the exit be reaped: under load, a wait that does not block
  /// has been seen to find nothing to reap, long after the exit was seen, which left the leader a zombie. Only an
  /// interrupted wait is tried again: one for a pid that is no child, as one reaped elsewhere, returns at once.
  static func reapExited(_ leader: pid_t) {
    guard isKillable(leader) else { return }
    var ignored: Int32 = 0
    while waitpid(leader, &ignored, 0) < 0, errno == EINTR {}
  }

  /// Whether the process group `leader` led, which it may still lead as a zombie, has no member but `leader`: then
  /// nothing is left in it to kill. A group the system cannot list is taken to have members.
  static func hasNoMemberBut(_ leader: pid_t) -> Bool {
    var members = [pid_t](repeating: 0, count: 4)
    let count = members.withUnsafeMutableBytes { proc_listpgrppids(leader, $0.baseAddress, Int32($0.count)) }
    guard count >= 0 else { return false }
    return members.prefix(Int(count)).allSatisfy { $0 == leader }
  }

  /// Forgets the child's pid after a wait that failed with `number`, and gives the failure to throw.
  private static func forgotten(_ child: RunningChild, after number: Int32) -> ChildProcessFailure {
    child.waitFailed()
    return .cannotRead(number)
  }

  /// The exit code, or 128 plus the signal that ended the child, as a shell reports it, from what `waitid` saw.
  private static func decoded(_ info: siginfo_t) -> Int32 {
    info.si_code == CLD_EXITED ? info.si_status & 0xFF : 128 + info.si_status
  }

  /// Stops the process group `root` leads, then `root` and the processes descended from it, then kills them
  /// all: those found below `root`, children first, then the group, which reaches its members that have left
  /// the tree, then `root`. `root` must not yet be reaped, so that no other group can have its id. Each is
  /// stopped before its children are listed. That narrows two windows of the walk without closing them: a fork
  /// under way when its parent is stopped still completes, and a stopped parent blocked in `waitpid` still reaps,
  /// which frees the pid it reaped. The walk ends after two passes in a row, a few milliseconds apart, find no new
  /// process, or after `maximumPasses`, as when one refuses to stop and keeps forking; then what was found is
  /// killed. What the walk misses in the group is killed with it all the same, as the group's kill is repeated
  /// until it reaches no process (``killedUntilEmpty(_:signals:limit:)``). Gives how many processes are left in the
  /// group once that has gone on for `groupKillLimit`, or 0 when none is.
  ///
  /// No process in this process's own group is stopped, as one that has joined it may have: it is only
  /// killed. The system hangs up and continues every process in a group that is orphaned while one of its
  /// members is stopped. While `root` lives, its parent, this process, keeps its group from being orphaned,
  /// so `root` is killed last, once the rest of its group has been.
  @discardableResult
  static func killTree(
    from root: pid_t, maximumPasses: Int = 32, signals: ProcessSignals = .system,
    groupKillLimit: Duration = standardGroupKillLimit
  ) -> Int {
    guard isKillable(root) else { return 0 }
    let group = group(ledBy: root)
    if let group { _ = signals.group(group, SIGSTOP) }
    var tree: [pid_t] = []
    func take(_ pid: pid_t) {
      if getpgid(pid) != getpgrp() { signals.process(pid, SIGSTOP) }
      tree.append(pid)
    }
    take(root)
    var quietPasses = 0
    var passes = 0
    while quietPasses < 2, passes < maximumPasses {
      if quietPasses > 0 { usleep(3_000) }
      passes += 1
      var grew = false
      for parent in tree {
        for child in children(of: parent) where isKillable(child) && !tree.contains(child) {
          take(child)
          grew = true
        }
      }
      quietPasses = grew ? 0 : quietPasses + 1
    }
    for pid in tree.dropFirst().reversed() { signals.process(pid, SIGKILL) }
    let left = group.map { killedUntilEmpty($0, signals: signals, limit: groupKillLimit) } ?? 0
    signals.process(root, SIGKILL)
    return left
  }

  /// Kills process group `group` again as ``killedUntilEmpty(signals:timer:until:eachGroup:)`` does, for at most
  /// `limit`, a round apart as soon as the system lets this thread run again.
  static func killedUntilEmpty(_ group: pid_t, signals: ProcessSignals, limit: Duration) -> Int {
    killedUntilEmpty(signals: signals, timer: .yielding, until: KillTimer.yielding.now() + limit) { visit in
      visit(group)
    }
  }

  /// Kills each process group `eachGroup` visits, round after round, until, ``quietRoundsToEnd`` rounds in a row,
  /// a kill reaches no process and `signals` then counts none in any group that has not exited, and gives how many
  /// are left: 0 then, or, once `deadline` by `timer` has passed, as many as are counted, at least one if the last
  /// kill, sent after the deadline passed, still reached one; 0 at once when it visits none. The first round is
  /// always repeated once, even past the deadline, as it may have taken that long. Rounds are `timer`'s pause apart,
  /// or its back-off once kills have reached nothing while members were left a few rounds in a row. A process a
  /// kill reaches runs none of its own code again, but a fork it had under way still completes: on macOS the new
  /// process joins the group after the kill went through it, with no kill of its own, so a later kill is what
  /// reaches it.
  ///
  /// That narrows the window for a process to outlive the kill, but does not prove it closed, as neither a kill nor
  /// the count is one step. `killpg` lists the group, then signals each member it listed that is still there. A
  /// member killed in an earlier round, or one exiting on its own, may be forking as the group is listed, and gone
  /// by the time it would be signaled, so the kill reaches nothing while its new process, joined after the listing,
  /// runs on; the count lists, then describes, in the same way. A fork completes before its process can exit, so
  /// that new process is in the group by the end of the round, and the next round's kill reaches it unless it forks
  /// and exits across that kill too: hence a second quiet round before the kill ends. The members counted then are
  /// those a kill cannot reach. One that cannot be signaled, as another user's, is left at the deadline, as is one
  /// started again each time a kill reaches it, or one that has not yet exited, as on a Mac too busy to run it.
  static func killedUntilEmpty(
    signals: ProcessSignals, timer: KillTimer, until deadline: Duration,
    eachGroup: (_ visit: (pid_t) -> Void) -> Void
  ) -> Int {
    var rounds = 0
    var quietRounds = 0
    var unreachedRounds = 0
    func left() -> Int {
      var left = 0
      eachGroup { left += signals.members($0) }
      return left
    }
    while true {
      // Read before the kill, so that the last kill comes after the deadline, however long this thread waited to
      // send it: a process that joined a group while it waited is reached all the same.
      let pastDeadline = rounds > 0 && timer.now() >= deadline
      rounds += 1
      var groups = 0
      var reached = false
      eachGroup {
        groups += 1
        if signals.group($0, SIGKILL) { reached = true }
      }
      // As when the ending holds no group: nothing to wait on.
      guard groups > 0 else { return 0 }
      if reached {
        quietRounds = 0
        unreachedRounds = 0
        if pastDeadline { return max(1, left()) }
        timer.pause()
        continue
      }
      let running = left()
      if running == 0 {
        quietRounds += 1
        unreachedRounds = 0
        if quietRounds == quietRoundsToEnd { return 0 }
        timer.pause()
      } else {
        quietRounds = 0
        unreachedRounds += 1
        if pastDeadline { return running }
        if unreachedRounds > unreachedRoundsBeforeBackOff { timer.backOff() } else { timer.pause() }
      }
    }
  }

  /// How many processes in group `group` the system describes as not exited now: past ``listedMembersLimit``, at
  /// least that many. Allocates nothing, as the ending counts with it. Tests stand in for the system's list of the
  /// group's members, which `listing` writes and gives the count of, and its description of each.
  static func runningMembers(
    of group: pid_t,
    listing: (pid_t, UnsafeMutableBufferPointer<pid_t>) -> Int = { group, pids in
      let bytes = UnsafeMutableRawBufferPointer(pids)
      return Int(proc_listpgrppids(group, bytes.baseAddress, Int32(bytes.count)))
    },
    notExited: (pid_t) -> Bool = hasNotExited
  ) -> Int {
    withUnsafeTemporaryAllocation(of: pid_t.self, capacity: listedMembersLimit) { pids in
      let count = listing(group, pids)
      guard count > 0 else { return 0 }
      let running = pids.prefix(count).count(where: notExited)
      // A full list may have left some out: one more is counted for them, so that the kill goes on.
      return count < listedMembersLimit ? running : running + 1
    }
  }

  /// The most members of a group listed at once to be counted: far more than a helper starts.
  private static let listedMembersLimit = 512

  /// Whether the system describes `pid` as a process that has not exited. The short description is given for
  /// another user's process too, as the full one is not.
  static func hasNotExited(_ pid: pid_t) -> Bool {
    var info = proc_bsdshortinfo()
    let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
    return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size && info.pbsi_status != SZOMB
  }

  /// Whether `pid` may be stopped and killed as part of a tree: never launchd, this process, or a pid that `kill`
  /// reads as a process group.
  static func isKillable(_ pid: pid_t) -> Bool { pid > 1 && pid != getpid() }

  /// The process group a child spawned as `root` leads, which may be signaled while `root` is not yet reaped: nil
  /// when `root` is not killable or is this process's own group's id, which `killpg` must never be given.
  static func group(ledBy root: pid_t) -> pid_t? { isKillable(root) && root != getpgrp() ? root : nil }

  /// The pids of `parent`'s children, as the system lists them now.
  private static func children(of parent: pid_t) -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 16)
    while true {
      let count = pids.withUnsafeMutableBytes { proc_listchildpids(parent, $0.baseAddress, Int32($0.count)) }
      guard count > 0 else { return [] }
      // A full buffer may have left some out.
      if Int(count) < pids.count { return Array(pids[..<Int(count)]) }
      pids = [pid_t](repeating: 0, count: pids.count * 2)
    }
  }
}

/// How a run reads its child's output once the child has exited, and what a test may change of it.
struct ChildReading: Sendable {
  /// How long the output is read for its end once the child has exited and been reaped, as a process it left may
  /// hold the output open. What the child printed is all in the pipe by its exit, and the read takes whatever is
  /// there before it looks at the time, so a runner that stalls for longer still reads all of it: this bounds only
  /// how long a process left behind can hold up the answer. What the exit killed has usually closed the output
  /// well within it.
  var exitGrace: Duration
  /// Called with the child's pid before each look at whether it has exited, on the thread that reads; a test stalls
  /// or reaps there.
  var beforeExitCheck: @Sendable (pid_t) -> Void

  static let standard = ChildReading(exitGrace: .milliseconds(250), beforeExitCheck: { _ in })
}

/// The child a run started, so that canceling the run kills it at once. Its pid, and its group in a slot of
/// `groups`, are held only until it is seen to exit, or a wait for it fails, and it is killed, with what it
/// started, at most once while it runs. Once the run has killed it, its group is killed again as it is seen to
/// exit, and it is reaped. One that exits on its own is left unreaped, and its group held, for the client's
/// ending to kill what it left there (``finished()``).
final class RunningChild: Sendable {
  private struct State {
    var pid: pid_t?
    var canceled = false
    var killed = false
    /// The child, once it has exited on its own and is not yet reaped.
    var exitedOnItsOwn: pid_t?
  }

  private let state = Mutex(State())
  private let groups: ChildGroups
  private let slot: Int
  private let leftRunning: @Sendable (Int) -> Void

  /// Nil when `groups` has no free slot. A kill that leaves processes running in the child's group is told to
  /// `leftRunning`, with how many.
  init?(groups: ChildGroups, leftRunning: @escaping @Sendable (Int) -> Void = { _ in }) {
    guard let slot = groups.reserve() else { return nil }
    self.groups = groups
    self.slot = slot
    self.leftRunning = leftRunning
  }

  var isCanceled: Bool { state.withLock { $0.canceled } }

  /// Whether the child is no longer held: seen to exit, or lost to a wait that failed.
  var isForgotten: Bool { state.withLock { $0.pid == nil } }

  /// Notes the spawned child; one whose run was canceled meanwhile is killed now.
  func started(_ pid: pid_t) {
    state.withLock { state in
      state.pid = pid
      groups.hold(pid, in: slot)
      if state.canceled { killTree(&state) }
    }
  }

  func cancel() {
    state.withLock { state in
      state.canceled = true
      killTree(&state)
    }
  }

  /// Kills the child and what it started, unless it has exited or is killed already.
  func kill() { state.withLock { killTree(&$0) } }

  /// Forgets the child, which has exited but is not yet reaped, and whether it is to be reaped now: so when the run
  /// killed it, once what it left in its group is killed. One that exited on its own is kept for ``finished()``.
  func exited() -> Bool {
    state.withLock { state in
      defer { state.pid = nil }
      guard state.killed else {
        state.exitedOnItsOwn = state.pid
        return false
      }
      groups.killAndForget(slot)
      return true
    }
  }

  /// Forgets the child without a signal, after a wait for it failed: it may have been reaped elsewhere.
  func waitFailed() {
    state.withLock { state in
      state.pid = nil
      groups.forget(slot)
    }
  }

  /// Gives back the slot, once the run is over. The slot of a child that exited on its own stays held, with the
  /// child unreaped, for the client's ending to kill what it left in its group (``ChildGroups/park(_:)``); the
  /// child is reaped now only when its group is held no longer, as when the ending killed it already.
  func finished() {
    state.withLock { state in
      if let leader = state.exitedOnItsOwn {
        if groups.park(slot) { return }
        ChildProcess.reapExited(leader)
      }
      groups.release(slot)
    }
  }

  private func killTree(_ state: inout State) {
    guard let pid = state.pid, !state.killed else { return }
    state.killed = true
    let left = ChildProcess.killTree(
      from: pid, signals: groups.signals, groupKillLimit: groups.groupKillLimit)
    if left > 0 { leftRunning(left) }
  }
}

/// The process groups of the helpers the client holds, for it to kill as it ends (``killAll()``): those of the
/// children running, when a terminating signal leaves no time to kill each tree, and those of children that exited
/// on their own, for what they left in their groups. A child reserves a slot before it is spawned and holds its
/// group there while it runs. Once its run is over, it gives the slot back, or parks its group there when it
/// exited on its own, unreaped (``park(_:)``). A parked group whose leader is its only member is let go, and the
/// leader reaped, as a slot is reserved (``reserve()``). A slot holds a group only until it is killed, by the
/// ending or once the run that killed its child sees the child exit (``killAndForget(_:)``), forgotten, or let go,
/// so that only one of them kills it, and it is never signaled once its leader is reaped. The slots take no lock
/// and allocate nothing as the client ends, so that its ending never waits on a run.
final class ChildGroups: Sendable {
  /// One element for each slot.
  private typealias PerSlot<Value: ~Copyable> = InlineArray<64, Value>
  private typealias Slots = PerSlot<Atomic<Int>>

  /// The groups of the children ``ChildProcess`` runs, killed as the client exits, or as a terminating signal
  /// ends it through the terminal's ending hook. Making the environment of any command run with a terminal on its
  /// standard input and output makes this, for that hook, and so registers the kill at exit; for every command
  /// but `tui`, it is a ``killAll()`` over empty slots.
  /// What its endings left running is warned of on standard error.
  static let running: ChildGroups = {
    // Swift's `main` ends through `exit`, which runs this; neither a SIGKILL, a SIGQUIT nor a crash does.
    _ = atexit { ChildGroups.endAtExit(ChildGroups.running) }
    return ofTheClient()
  }()

  /// The exit handler's ending of `groups`: the process is marked as exiting first
  /// (``StandardTerminalDevice/beginExiting()``), so that no SIGINT, SIGTERM or SIGHUP, as a Ctrl-C or the terminal
  /// closing sends, ends it before the kills are over and what they left is told, whether or not the terminal is
  /// still open, or let go meanwhile. A terminating signal's ending is not this one: that signal ends it.
  static func endAtExit(_ groups: ChildGroups) {
    StandardTerminalDevice.beginExiting()
    groups.killAll()
  }

  /// Groups as the client's own are made, warning of what their endings leave running, whose kills tests may stand
  /// in for.
  static func ofTheClient(signals: ProcessSignals = .system) -> ChildGroups {
    ChildGroups(signals: signals, leftRunning: warnOfLeftRunning)
  }
  /// How long the client's ending goes on repeating its kills while they still reach a process, or find one left,
  /// over all groups and endings together, from the first ending, unless a test says otherwise: long enough for
  /// the processes killed to exit, and forks under way as they were killed to land and be killed, on a Mac busy
  /// enough to hold the ending's thread up for a second, and short enough not to hold the quit up for long. Only a
  /// group that does not empty keeps the kills going that long.
  static let standardEndingKillLimit = Duration.seconds(3)
  /// The most children held at once, running or parked.
  static let capacity = Slots.count

  /// The wait before looking again at a slot found busy, in microseconds: a slot stays busy while its group's kill
  /// is repeated.
  private static let busyPause: useconds_t = 50
  /// ``endingDeadline`` until the client is ending.
  private static let notEnding = Int.min

  private static let free = 0
  private static let reserved = -1
  /// While the slot's group is signaled, or looked at to be let go, so that the group is not forgotten, and its
  /// leader not reaped, until that is done.
  private static let busy = -2
  /// Added to a group's id for a group parked: its leader has exited on its own, is unreaped, and is no run's.
  private static let parked = 1 << 32

  private let slots: Slots
  /// When the ending stops repeating its kills, in nanoseconds by ``timer``: set once, for good, as
  /// the client first begins to end (``beginEnding()``), so that it also says the client is ending.
  private let endingDeadline = Atomic(ChildGroups.notEnding)
  /// How its kills send their signals, and those of the child's tree that its run kills (``RunningChild``).
  let signals: ProcessSignals
  private let timer: KillTimer
  /// How long a run's kill of its child's group is repeated, each time it kills it
  /// (``ChildProcess/killTree(from:maximumPasses:signals:groupKillLimit:)``).
  let groupKillLimit: Duration
  /// How long the ending's kills are repeated, over all groups and endings together, from the first ending.
  private let endingKillLimit: Duration
  /// Told how many processes an ending's kills left in the groups it took, when they left any.
  private let leftRunning: @Sendable (Int) -> Void

  init(
    signals: ProcessSignals = .system, timer: KillTimer = .system,
    groupKillLimit: Duration = ChildProcess.standardGroupKillLimit,
    endingKillLimit: Duration = ChildGroups.standardEndingKillLimit,
    leftRunning: @escaping @Sendable (Int) -> Void = { _ in }
  ) {
    slots = Slots { _ in Atomic(Self.free) }
    self.signals = signals
    self.timer = timer
    self.groupKillLimit = groupKillLimit
    self.endingKillLimit = endingKillLimit
    self.leftRunning = leftRunning
  }

  /// A free slot, now reserved; nil when every one is taken, or once the client is ending. Parked groups with no
  /// member left but their leader are let go first.
  func reserve() -> Int? {
    guard endingDeadline.load(ordering: .sequentiallyConsistent) == Self.notEnding else { return nil }
    letGoOfEmptyGroups()
    for slot in slots.indices where exchange(slot, from: Self.free, to: Self.reserved) { return slot }
    return nil
  }

  /// Holds the group `leader` leads in `slot`, unless no group may be signaled for it
  /// (``ChildProcess/group(ledBy:)``). Once the client is ending, the group is killed at once, as the ending may
  /// have looked at the slot before it was held: on this thread, at the user-interactive quality of service as the
  /// ending's kills are, within the ending's limit. An ending that comes to the slot while those kills are under way
  /// waits for them; one that looked at it before it was held does not, so the process can exit before they are
  /// over. `leader` must not yet be reaped.
  func hold(_ leader: pid_t, in slot: Int) {
    guard let group = ChildProcess.group(ledBy: leader) else { return }
    // Sequentially consistent with the ending's, so that one of the two sees the other.
    slots[slot].store(Int(group), ordering: .sequentiallyConsistent)
    let deadline = endingDeadline.load(ordering: .sequentiallyConsistent)
    guard deadline != Self.notEnding else { return }
    _ = Self.atUserInteractiveQualityOfService { kill(slot..<slot + 1, repeatingUntil: deadline) }
  }

  /// Parks the group held in `slot`, whose leader has exited on its own and is not reaped, and gives the slot up:
  /// the group is killed by the ending, or let go once it is empty, and its leader reaped then. False when the slot
  /// holds no group, as once the ending has killed it, so that the caller reaps the leader and frees the slot.
  func park(_ slot: Int) -> Bool {
    while true {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      if held == Self.busy {
        usleep(Self.busyPause)
        continue
      }
      guard held > 1, held < Self.parked else { return false }
      if exchange(slot, from: held, to: held + Self.parked) { return true }
    }
  }

  /// Forgets the group held in `slot`, before its leader is reaped, waiting out a signal to it under way.
  func forget(_ slot: Int) {
    while true {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      if held == Self.busy {
        usleep(Self.busyPause)
        continue
      }
      if exchange(slot, from: held, to: Self.reserved) { return }
    }
  }

  /// Forgets the group held in `slot`, then frees the slot.
  func release(_ slot: Int) {
    forget(slot)
    slots[slot].store(Self.free, ordering: .sequentiallyConsistent)
  }

  /// Kills every group held, parked ones too, and from now on every group as it is held, and refuses new
  /// children, and gives how many processes were left in them, telling `leftRunning` when any were. The groups are
  /// killed together, as a run kills its child's (``ChildProcess/killedUntilEmpty(signals:timer:until:eachGroup:)``),
  /// repeated until nothing is left, for up to ``endingKillLimit`` after the first ending began, a limit that every
  /// ending and every group held after it share: so an ending takes at most about that long, however many groups it
  /// kills. What left a child's group is not reached. The kills run at the user-interactive quality of service
  /// (``atUserInteractiveQualityOfService(_:)``). Two endings may run at once, as two terminating signals can: a
  /// group the other is signaling is waited for, so that neither ends the process before it is killed. Each ending
  /// tells only of the groups it took, which no other ending takes, so a second one tells nothing of the first's;
  /// nor is a group killed as it is held told of.
  @discardableResult
  func killAll() -> Int {
    Self.atUserInteractiveQualityOfService {
      let left = kill(slots.indices, repeatingUntil: beginEnding())
      if left > 0 { leftRunning(left) }
      return left
    }
  }

  /// Runs `body`, the ending's kills, on this thread at the user-interactive quality of service, so that a busy Mac
  /// runs them ahead of the work they kill, then puts the thread's own back. Allocates nothing.
  private static func atUserInteractiveQualityOfService(_ body: () -> Int) -> Int {
    var ownClass = QOS_CLASS_UNSPECIFIED
    var ownPriority: Int32 = 0
    _ = pthread_get_qos_class_np(pthread_self(), &ownClass, &ownPriority)
    _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    // A thread with no class of its own cannot be given none back: it keeps the raised one, which is harmless, as
    // both real endings, the exit handler and a terminating signal's, end the process straight after, and a lookup
    // holds its group on a queue's thread, which has a class.
    defer {
      if ownClass != QOS_CLASS_UNSPECIFIED { _ = pthread_set_qos_class_self_np(ownClass, ownPriority) }
    }
    return body()
  }

  /// Warns on standard error, as ``warnLeftRunning(_:restoring:writing:)`` does, once the open terminal, if there
  /// is one, is put back. The warning is written without waiting on a standard error that has stopped reading, as a
  /// stalled connection's has, and dropped when it cannot be written, so that it neither holds up the client's end
  /// nor stops it: what it cannot write in 100 ms is dropped.
  static func warnOfLeftRunning(_ members: Int) {
    warnLeftRunning(members, restoring: StandardTerminalDevice.restoreTheOpenTerminal) {
      writeBriefly($0, to: STDERR_FILENO)
    }
  }

  /// Warns, with the line the client's log lines on standard error read as, that an ending left `members` processes
  /// running in the helpers' groups: once `restore` has put the terminal back, so that it is never written over the
  /// TUI in raw mode.
  static func warnLeftRunning(
    _ members: Int, restoring restore: () -> Void, writing write: (String) -> Void
  ) {
    restore()
    write(TerminalLogHandler.line(.warning, "tui_quit_left_running", ["members": "\(members)"]))
  }

  /// Marks the client as ending, and gives when the ending's repeated kills stop, in nanoseconds by ``timer``:
  /// ``endingKillLimit`` after the first call, which every later call is given too.
  func beginEnding() -> Int {
    let limit = (timer.now() + endingKillLimit).wholeNanoseconds
    let (first, earlier) = endingDeadline.compareExchange(
      expected: Self.notEnding, desired: limit, ordering: .sequentiallyConsistent)
    return first ? limit : earlier
  }

  /// Kills the group held in `slot` once and forgets it, as `kill(_:repeatingUntil:)` does.
  func killAndForget(_ slot: Int) { _ = kill(slot..<slot + 1, repeatingUntil: nil) }

  /// Kills the groups held in `range` and forgets them, waiting out a signal to one under way; a slot that
  /// holds none, as when its group was killed already, is left alone. Each leader must not yet be reaped,
  /// though it may have exited: until it is reaped its pid is no other process's, so no other group can have
  /// that id. So each slot stays busy, which keeps its leader from being reaped, until the last signal is
  /// sent. When there is a `deadline`, the groups are killed together until nothing is left in them, or the
  /// deadline passes (``ChildProcess/killedUntilEmpty(signals:timer:until:eachGroup:)``), and how many processes
  /// were left is given; without one, each is killed once, and 0 is given. A group with only zombies left, as its
  /// unreaped leader is, is reached by none. The leader of a parked group is reaped at the end, and its slot freed,
  /// as no run holds either.
  private func kill(_ range: Range<Int>, repeatingUntil deadline: Int?) -> Int {
    // What each slot held as it was taken, or `free`: a fixed array, as the ending allocates nothing.
    var taken = PerSlot<Int>(repeating: Self.free)
    for slot in range {
      guard let held = take(slot) else { continue }
      taken[slot] = held
    }
    func eachGroup(_ visit: (pid_t) -> Void) {
      for slot in range where taken[slot] != Self.free { visit(pid_t(taken[slot] % Self.parked)) }
    }
    var left = 0
    if let deadline {
      left = ChildProcess.killedUntilEmpty(
        signals: signals, timer: timer, until: .nanoseconds(deadline), eachGroup: eachGroup)
    } else {
      eachGroup { _ = signals.group($0, SIGKILL) }
    }
    for slot in range where taken[slot] != Self.free {
      guard taken[slot] > Self.parked else {
        slots[slot].store(Self.reserved, ordering: .sequentiallyConsistent)
        continue
      }
      ChildProcess.reapExited(pid_t(taken[slot] - Self.parked))
      slots[slot].store(Self.free, ordering: .sequentiallyConsistent)
    }
    return left
  }

  /// Marks `slot` busy and gives what it held, waiting while it is busy already; nil when it holds no group.
  private func take(_ slot: Int) -> Int? {
    while true {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      if held == Self.busy {
        usleep(Self.busyPause)
        continue
      }
      guard held > 1 else { return nil }
      if exchange(slot, from: held, to: Self.busy) { return held }
    }
  }

  /// Lets go of each parked group with no member left but its leader, which is reaped, as there is nothing left in
  /// it to kill. A group still with members stays parked.
  private func letGoOfEmptyGroups() {
    for slot in slots.indices {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      guard held > Self.parked, exchange(slot, from: held, to: Self.busy) else { continue }
      let leader = pid_t(held - Self.parked)
      guard ChildProcess.hasNoMemberBut(leader) else {
        slots[slot].store(held, ordering: .sequentiallyConsistent)
        continue
      }
      ChildProcess.reapExited(leader)
      slots[slot].store(Self.free, ordering: .sequentiallyConsistent)
    }
  }

  /// Whether `slot` held `expected`, and now holds `desired`.
  private func exchange(_ slot: Int, from expected: Int, to desired: Int) -> Bool {
    let (exchanged, _) = slots[slot].compareExchange(
      expected: expected, desired: desired, ordering: .sequentiallyConsistent)
    return exchanged
  }
}

/// How a kill sends its signals: to the system, or, in a test, to a record of them.
struct ProcessSignals: Sendable {
  /// Sends a signal to one process.
  var process: @Sendable (pid_t, Int32) -> Void
  /// Sends a signal to every process in a group, and gives whether it reached one: not when the group is gone,
  /// nor, on macOS, when only zombies are left in it.
  var group: @Sendable (pid_t, Int32) -> Bool
  /// Counts the processes in a group that have not exited, after a kill of it reached none.
  var members: @Sendable (pid_t) -> Int = { ChildProcess.runningMembers(of: $0) }

  static let system = ProcessSignals(process: { _ = kill($0, $1) }, group: { killpg($0, $1) == 0 })
}

/// The time a group's repeated kills are bounded by, and the waits between two rounds of them: the system's, or a
/// test's own.
struct KillTimer: Sendable {
  /// The time passed since a fixed instant.
  var now: @Sendable () -> Duration
  /// The wait between two rounds.
  var pause: @Sendable () -> Void
  /// The wait between two rounds once kills have reached nothing while members were left, a few rounds in a row.
  var backOff: @Sendable () -> Void

  /// The ending's, a millisecond between rounds, so that the processes it kills get the CPU as it quits, and 10 ms
  /// once it backs off, so that counting a member it cannot kill does not keep the system's process list busy, at
  /// the ending's quality of service, for its whole limit.
  static let system = KillTimer(now: elapsed, pause: millisecond, backOff: { _ = usleep(10_000) })
  /// A run's, back at once, so that a process just started in the group has no time to fork in turn, while letting
  /// those killed run to their exit on a busy Mac.
  static let yielding = KillTimer(now: elapsed, pause: { _ = sched_yield() }, backOff: millisecond)

  private static let start = ContinuousClock.now
  private static let elapsed: @Sendable () -> Duration = { ContinuousClock.now - start }
  private static let millisecond: @Sendable () -> Void = { _ = usleep(1_000) }
}

extension Duration {
  fileprivate var wholeNanoseconds: Int {
    Int(components.seconds) * 1_000_000_000 + Int(components.attoseconds / 1_000_000_000)
  }
}
