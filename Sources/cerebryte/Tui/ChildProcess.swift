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
  /// How long a run waits for its child to exit once it has killed it, unless a test says otherwise, before it gives
  /// up on it, as on one SIGKILL cannot end, such as one stuck in a hung file system (``killAndAwaitExit(_:_:)``).
  /// In 4,749 kills under parallel test suites, at load averages of 18 to 26, the wait took a median of 0, a p99 of
  /// 428 ms and at most 2.8 s. A child that exits ends the wait as it does, so the limit costs time only for one that
  /// is truly stuck, while a tighter one would take a slow death under load for a child that cannot be killed.
  static let standardExitWaitLimit = Duration.seconds(5)
  /// How long the wait for a killed child to exit looks again a pause apart before it backs off: 90% of the waits
  /// measured for ``standardExitWaitLimit`` ended within about this long.
  private static let exitWaitPausedFor = Duration.milliseconds(50)
  /// How many rounds in a row the kill of a child's group must reach nothing, and find nothing left, before it
  /// ends: one more than the round in which a fork's new process can join the group unseen
  /// (``killedUntilEmpty(signals:timer:until:eachGroup:)``).
  private static let quietRoundsToEnd = 2
  /// How many rounds in a row a kill may reach nothing while members are left, as another user's process is, before
  /// the rounds are spaced out by ``KillTimer/backOff``: past a few, such a member is not one a fork left unseen,
  /// and counting it back to back would only keep the system's process list busy until the limit.
  private static let unreachedRoundsBeforeBackOff = 3
  /// How long a reap of a child seen to exit tries again while the system has nothing to reap
  /// (``reapExited(_:timer:limit:)``).
  static let reapLimit = Duration.milliseconds(50)

  /// Runs the program at `path` with `arguments`, in `environment` less what a child is never given (``scrubbed``),
  /// until it exits or `timeout` passes. SIGINT, SIGTERM and SIGHUP are reset to their default action and no
  /// signal is blocked in the child, whatever this process ignores or blocks. The status is the exit code, or 128
  /// plus the signal that ended it. A child still running at the deadline, or printing more than ``outputLimit``,
  /// is killed, and so is one whose task is canceled, at once; it is reaped once the sweep has finished off its
  /// group.
  ///
  /// The child leads a process group of its own, so that stopping it to kill it never stops a process in this
  /// process's group. It is not the terminal's foreground group: a Ctrl-C or a closed terminal does not reach it, and
  /// reading the terminal would stop it until the deadline. Its group is held in `groups` while it runs, for the
  /// client to kill as it ends (``ChildGroups/killAll()``); with every slot taken, by children running or by groups
  /// still holding what an exited child left, or once the client is ending, no child is started. Killing it kills
  /// what it started too: its group, and what left the group, found by following the process tree down from it
  /// (``killTree(from:maximumPasses:signals:groupKillLimit:)``). Once a child it killed has exited, its group is
  /// handed, with the child unreaped, to the sweep, which repeats its kills in the background
  /// (``ChildGroups/sweep(_:leftRunning:finishedOff:notReaped:)``): it tells `finishedOff` when it killed something
  /// there, and `leftRunning`, with how many, when processes are still running there once it gives up; a leader left
  /// unreaped at the reap's limit (``reapExited(_:timer:limit:)``) is told to `notReaped`. A child still not seen to
  /// exit once the groups' wait for it after its kill has given up (``standardExitWaitLimit``), as one SIGKILL cannot
  /// end, is told to `notExited`, and its group stays held, with it unreaped, for the client's ending to kill, until
  /// it exits and is handed to the sweep (``ChildGroups/keepUnseen(_:leftRunning:finishedOff:notReaped:)``). A child
  /// that exits on its own is left unreaped, and its group held, so that what it left in the group runs until the
  /// client ends and kills it, unless nothing is left in it before then. A process that has left both its tree and
  /// its group, such as one in a group or session of its own whose parent had exited already, is never found. Such a
  /// process may hold the child's output open, so the output is not read past a kill, nor for more than
  /// ``ChildReading/exitGrace`` once the child has exited: `outputHeld` says the output was still open when that
  /// ended the read.
  static func run(
    _ path: String, _ arguments: [String], environment: [String: String], timeout: Duration,
    groups: ChildGroups = .running, reading: ChildReading = .standard,
    leftRunning: @escaping @Sendable (Int) -> Void = { _ in },
    finishedOff: @escaping @Sendable () -> Void = {}, notReaped: @escaping @Sendable () -> Void = {},
    notExited: @escaping @Sendable () -> Void = {}
  ) async throws(ChildProcessFailure) -> (status: Int32, stdout: Data, outputHeld: Bool) {
    let given = scrubbed(environment)
    guard
      let child = RunningChild(
        groups: groups, leftRunning: leftRunning, finishedOff: finishedOff, notReaped: notReaped,
        notExited: notExited)
    else {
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
      killAndAwaitExit(pid, child)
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
        if let exited = try reaped(pid, child) {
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
        if let status = try reaped(pid, child) { return status }
        guard ContinuousClock.now < deadline else { throw .timedOut }
        usleep(5_000)
      }
    } catch {
      // A wait that failed leaves the child's pid unknown, as one reaped elsewhere may be another process's now.
      if error == .timedOut { killAndAwaitExit(pid, child) }
      throw error
    }
  }

  /// Kills the child and waits for it to exit, unless it has been seen to exit already or a wait for it failed: its
  /// pid may be another process's then, even another child's, whose wait this would take. The kill stops the child
  /// before it kills it, so the wait looks again while it is only stopped, until it has exited: by the groups' timer,
  /// a pause apart for the first ``exitWaitPausedFor``, as a killed child mostly exits by then, and a back-off apart
  /// after that. A child still not seen to exit once the groups' exit wait limit has passed, as one SIGKILL cannot
  /// end, is given up on, and told of (``RunningChild/gaveUpOnItsExit()``): its run ends, and its group stays held.
  private static func killAndAwaitExit(_ pid: pid_t, _ child: RunningChild) {
    guard !child.isForgotten else { return }
    child.kill()
    let timer = child.timer
    let began = timer.now()
    while true {
      do throws(ChildProcessFailure) {
        if try reaped(pid, child) != nil { return }
      } catch {
        return
      }
      let waited = timer.now() - began
      guard waited < child.exitWaitLimit else {
        child.gaveUpOnItsExit()
        return
      }
      if waited < exitWaitPausedFor { timer.pause() } else { timer.backOff() }
    }
  }

  /// The status of a child that has exited; nil while it runs. It is forgotten as it is seen to exit, so that a
  /// cancel never signals its pid, and left unreaped, so that its group's id can be no other's: for the sweep to
  /// finish off what is left in its group, when the run killed it, or for the client's ending to kill what it left
  /// there, when it exited on its own (``RunningChild/finished()``). A wait that fails forgets it too, without a
  /// signal, as it may have been reaped elsewhere. A child that is only stopped has not exited.
  private static func reaped(_ pid: pid_t, _ child: RunningChild) throws(ChildProcessFailure) -> Int32? {
    switch look(atExitOf: pid) {
    case .exited(let info):
      child.exited()
      return decoded(info)
    case .notExited: return nil
    case .failed(let number): throw forgotten(child, after: number)
    }
  }

  /// What a look at whether a child of this process has exited finds, without waiting or reaping it.
  enum ExitLook {
    /// It has exited, as `waitid` reported.
    case exited(siginfo_t)
    case notExited
    /// The wait failed with this error, as for a pid reaped elsewhere, which is no child any longer.
    case failed(Int32)
  }

  /// Looks once at whether `pid`, a child of this process, has exited, without waiting or reaping it.
  static func look(atExitOf pid: pid_t) -> ExitLook {
    var info = siginfo_t()
    while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) != 0 {
      guard errno == EINTR else { return .failed(errno) }
    }
    return info.si_pid == pid && isExit(info.si_code) ? .exited(info) : .notExited
  }

  /// Whether `code`, a `waitid` report's, tells of an exit. `waitid` asked for exits only, with `WEXITED` and not
  /// `WSTOPPED`, reports a child that is only stopped too, as `CLD_STOPPED`: it did so for 200 of 200 children
  /// stopped with `SIGSTOP`, with `WNOHANG`, and 50 of 50 without it, on macOS. A stop, as the kill's own `SIGSTOP`
  /// or a `SIGTTIN` from reading the terminal, is not an exit, and neither is a trap or a continue.
  private static func isExit(_ code: Int32) -> Bool {
    code == CLD_EXITED || code == CLD_KILLED || code == CLD_DUMPED
  }

  /// Reaps `leader`, a child of this process that has been seen to exit, unless it is one no child can be. The wait
  /// never blocks, so that a leader that has not yet exited, which no caller should pass, cannot hold the caller up:
  /// while there is nothing to reap, it is tried again, `timer`'s pause apart, until `limit` has passed by `timer`,
  /// and then the leader is left as it is. False only then: a pid that is no child of this process, as one reaped
  /// elsewhere, has nothing to reap, at once.
  @discardableResult
  static func reapExited(_ leader: pid_t, timer: KillTimer = .system, limit: Duration = reapLimit) -> Bool {
    guard isKillable(leader) else { return true }
    let ends = timer.now() + limit
    var ignored: Int32 = 0
    while true {
      let reaped = waitpid(leader, &ignored, WNOHANG)
      if reaped < 0, errno == EINTR { continue }
      guard reaped == 0 else { return true }
      guard timer.now() < ends else { return false }
      timer.pause()
    }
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
  /// `limit`, with the rounds ``KillTimer/system``'s pause or back-off apart, as the client's ending's are. The
  /// tree was stopped before it was killed: a process that was stopped, or that a kill reached, runs none of its own
  /// code again, so it starts no fork. Only the new process of a fork already under way runs between two rounds,
  /// unstopped, for about a pause, and in that time it may fork more than once. The next round reaches what it
  /// started in the group, but one that leaves the group in that window escapes the group's kill: a window the
  /// pause narrows, not closes. Going round again at once would keep a CPU from the processes the kills wait on to
  /// exit.
  static func killedUntilEmpty(_ group: pid_t, signals: ProcessSignals, limit: Duration) -> Int {
    killedUntilEmpty(signals: signals, timer: .system, until: KillTimer.system.now() + limit) { visit in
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
    var kill = RepeatedKill(until: deadline)
    while true {
      switch kill.round(signals: signals, timer: timer, eachGroup: eachGroup) {
      case .pause: timer.pause()
      case .backOff: timer.backOff()
      case .ended(let left): return left
      }
    }
  }

  /// The state of a kill repeated round after round, as ``killedUntilEmpty(signals:timer:until:eachGroup:)``
  /// repeats it, one round at a time, so that the client's sweep can repeat the kills of several groups, each to a
  /// deadline of its own, in rounds together. Once the rounds are quiet, the kill ends only once `notBefore` has
  /// passed too, pausing till then, not backing off, so that a process a fork still under way adds to the group
  /// runs for about a pause, not a back-off, before a kill reaches it.
  struct RepeatedKill {
    /// What comes after a round: a pause, a back-off, or the end, with how many processes were left.
    enum Next: Equatable {
      case pause, backOff
      case ended(Int)
    }

    let deadline: Duration
    let notBefore: Duration
    private var rounds = 0
    private var quietRounds = 0
    private var unreachedRounds = 0
    /// Whether a round's kill reached a process.
    private(set) var reachedAny = false

    init(until deadline: Duration, notBefore: Duration = .zero) {
      self.deadline = deadline
      self.notBefore = notBefore
    }

    mutating func round(
      signals: ProcessSignals, timer: KillTimer, eachGroup: (_ visit: (pid_t) -> Void) -> Void
    ) -> Next {
      func left() -> Int {
        var left = 0
        eachGroup { left += signals.members($0) }
        return left
      }
      // Read before the kill, so that the last kill comes after the deadline, however long this thread waited to
      // send it: a process that joined a group while it waited is reached all the same.
      let now = rounds > 0 ? timer.now() : nil
      let pastDeadline = now.map { $0 >= deadline } ?? false
      rounds += 1
      var groups = 0
      var reached = false
      eachGroup {
        groups += 1
        if signals.group($0, SIGKILL) { reached = true }
      }
      // As when the ending holds no group: nothing to wait on.
      guard groups > 0 else { return .ended(0) }
      if reached {
        reachedAny = true
        quietRounds = 0
        unreachedRounds = 0
        return pastDeadline ? .ended(max(1, left())) : .pause
      }
      let running = left()
      if running == 0 {
        quietRounds += 1
        unreachedRounds = 0
        guard quietRounds >= quietRoundsToEnd else { return .pause }
        return (now ?? timer.now()) >= notBefore ? .ended(0) : .pause
      }
      quietRounds = 0
      unreachedRounds += 1
      if pastDeadline { return .ended(running) }
      return unreachedRounds > unreachedRoundsBeforeBackOff ? .backOff : .pause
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
/// started, at most once while it runs. Once the run has killed it and seen it exit, its group is handed, with it
/// unreaped, to the sweep, which finishes off the group and then reaps it. One that exits on its own is left
/// unreaped, and its group held, for the client's ending to kill what it left there (``finished()``). One its run
/// killed and gave up waiting for is left unreaped too, and its group held, until it is seen to exit.
final class RunningChild: Sendable {
  private struct State {
    var pid: pid_t?
    var canceled = false
    var killed = false
    /// The child, once it has exited on its own and is not yet reaped.
    var exitedOnItsOwn: pid_t?
    /// The child, once it has exited after the run killed it and is not yet reaped.
    var exitedOnceKilled: pid_t?
  }

  private let state = Mutex(State())
  private let groups: ChildGroups
  private let slot: Int
  private let leftRunning: @Sendable (Int) -> Void
  private let finishedOff: @Sendable () -> Void
  private let notReaped: @Sendable () -> Void
  private let notExited: @Sendable () -> Void

  /// Nil when `groups` has no free slot. Once the run has killed the child, and seen it exit, its group is handed
  /// to the sweep: if the sweep's kills still reach a process there and the group then empties, it tells
  /// `finishedOff`; if processes are still running in the group once it gives up, it tells `leftRunning`, with how
  /// many. A leader of this run's, or of an earlier one's parked group let go of as this one's slot is reserved,
  /// left unreaped at the reap's limit (``ChildProcess/reapExited(_:timer:limit:)``) is told to `notReaped`. A
  /// child the run killed and gave up waiting for is told to `notExited` (``gaveUpOnItsExit()``).
  init?(
    groups: ChildGroups, leftRunning: @escaping @Sendable (Int) -> Void = { _ in },
    finishedOff: @escaping @Sendable () -> Void = {}, notReaped: @escaping @Sendable () -> Void = {},
    notExited: @escaping @Sendable () -> Void = {}
  ) {
    guard let slot = groups.reserve(notReaped: notReaped) else { return nil }
    self.groups = groups
    self.slot = slot
    self.leftRunning = leftRunning
    self.finishedOff = finishedOff
    self.notReaped = notReaped
    self.notExited = notExited
  }

  /// What the wait for the child to exit once its run has killed it goes by, and how long it waits.
  var timer: KillTimer { groups.timer }
  var exitWaitLimit: Duration { groups.exitWaitLimit }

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

  /// Forgets the child, which has exited but is not yet reaped, and keeps it unreaped for ``finished()``, whether
  /// it exited on its own or once the run killed it.
  func exited() {
    state.withLock { state in
      defer { state.pid = nil }
      if state.killed { state.exitedOnceKilled = state.pid } else { state.exitedOnItsOwn = state.pid }
    }
  }

  /// Tells that the run, having killed the child, gave up waiting for it to exit.
  func gaveUpOnItsExit() { notExited() }

  /// Forgets the child without a signal, after a wait for it failed: it may have been reaped elsewhere.
  func waitFailed() {
    state.withLock { state in
      state.pid = nil
      groups.forget(slot)
    }
  }

  /// Gives back the slot, once the run is over. The slot of a child that exited on its own stays held, with the child
  /// unreaped, for the client's ending to kill what it left in its group (``ChildGroups/park(_:)``); that of a child
  /// the run killed is handed to the sweep, with the child unreaped, to finish off what is left in its group
  /// (``ChildGroups/sweep(_:leftRunning:finishedOff:notReaped:)``). Either child is reaped now only when its group is
  /// held no longer, as when the ending killed it already. The slot of a child the run killed but did not see exit
  /// stays held, with the child unreaped, until it has
  /// (``ChildGroups/keepUnseen(_:leftRunning:finishedOff:notReaped:)``); the child is never reaped here, as it may
  /// still run.
  func finished() {
    state.withLock { state in
      if let leader = state.exitedOnceKilled {
        if groups.sweep(slot, leftRunning: leftRunning, finishedOff: finishedOff, notReaped: notReaped) {
          return
        }
        if !ChildProcess.reapExited(leader) { notReaped() }
      }
      if let leader = state.exitedOnItsOwn {
        if groups.park(slot) { return }
        if !ChildProcess.reapExited(leader) { notReaped() }
      }
      if state.killed, state.pid != nil,
        groups.keepUnseen(slot, leftRunning: leftRunning, finishedOff: finishedOff, notReaped: notReaped)
      {
        return
      }
      groups.release(slot)
    }
  }

  /// Kills the child's tree once. What the kill leaves in its group is the sweep's, once the child has exited.
  private func killTree(_ state: inout State) {
    guard let pid = state.pid, !state.killed else { return }
    state.killed = true
    ChildProcess.killTree(from: pid, signals: groups.signals, groupKillLimit: groups.groupKillLimit)
  }
}

/// The process groups of the helpers the client holds, for it to kill as it ends (``killAll()``): those of the
/// children running, when a terminating signal leaves no time to kill each tree, and those of children that exited on
/// their own, for what they left in their groups. A child reserves a slot before it is spawned and holds its group
/// there while it runs. Once its run is over, it gives the slot back, parks its group there when it exited on its
/// own, unreaped (``park(_:)``), or hands it to the sweep when the run killed it, unreaped too
/// (``sweep(_:leftRunning:finishedOff:notReaped:)``), or keeps it held when the run killed it but gave up waiting for
/// it to exit (``keepUnseen(_:leftRunning:finishedOff:notReaped:)``). A parked group whose leader is its only member
/// is let go, and the leader reaped, and a kept one whose leader has exited is handed to the sweep, as a slot is
/// reserved (``reserve(notReaped:)``). A slot holds a group only until it is killed,
/// by the ending or the sweep, forgotten, or let go, so that only one of them kills it at a time, and it is never
/// signaled once its leader is reaped. The slots take no lock and allocate nothing as the client ends, so that its
/// ending never waits on a run.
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
  /// How long the sweep goes on repeating the kills of a group a run killed, while they still reach a process, or
  /// find one left, from when the run handed it over, unless a test says otherwise: as long as the client's ending
  /// may, for the same reasons. A group that does not empty by then is warned of, and stays parked.
  static let standardSweepLimit = Duration.seconds(3)
  /// How long the sweep watches a group a run killed before it may end on rounds that find nothing, unless a test
  /// says otherwise: a fork under way as the run's kill ended can add a process to the group well after it. About
  /// twice the latest such a process was seen to start, under the load of a parallel test suite, in kills of a
  /// helper forking as fast as it can: 146 ms after the run's last kill, with its rounds back to back. With them a
  /// millisecond apart, none was seen to join after a kill that ended finding nothing, in 192 such kills. One that
  /// joins later, while the sweep goes on killing what a kill still reaches or finds left, is killed all the same.
  static let standardSweepWatch = Duration.milliseconds(300)
  /// The most children held at once, running, parked, or being swept.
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
  /// Added to a group's id for a group handed to the sweep (``sweep(_:leftRunning:finishedOff:notReaped:)``): its
  /// leader was killed by its run, has exited, is unreaped, and is no run's.
  private static let forTheSweep = 2 << 32

  /// Added to a group's id for a group kept as its run gave up waiting for its leader, which it killed, to exit
  /// (``keepUnseen(_:leftRunning:finishedOff:notReaped:)``): the leader may still run, is unreaped, and is no run's.
  private static let killedUnseen = 3 << 32
  /// Added to a group's id for a parked group whose leader was reported exited but could not be reaped at the reap's
  /// limit, and was told of (``reserve(notReaped:)``): its group may still hold members, and it is no run's.
  private static let parkedUnseen = 4 << 32

  private let slots: Slots
  /// When the ending stops repeating its kills, in nanoseconds by ``timer``: set once, for good, as
  /// the client first begins to end (``beginEnding()``), so that it also says the client is ending.
  private let endingDeadline = Atomic(ChildGroups.notEnding)
  /// How its kills send their signals, and those of the child's tree that its run kills (``RunningChild``).
  let signals: ProcessSignals
  /// What the kills' rounds, and a run's wait for its killed child to exit, go by.
  let timer: KillTimer
  /// How long a run's kill of its child's group is repeated, each time it kills it
  /// (``ChildProcess/killTree(from:maximumPasses:signals:groupKillLimit:)``).
  let groupKillLimit: Duration
  /// How long a run waits for its child to exit once it has killed it (``ChildProcess/standardExitWaitLimit``).
  let exitWaitLimit: Duration
  /// How long the ending's kills are repeated, over all groups and endings together, from the first ending.
  private let endingKillLimit: Duration
  /// Told how many processes an ending's kills left in the groups it took, when they left any.
  private let leftRunning: @Sendable (Int) -> Void
  /// How long the sweep repeats a group's kills, and watches it, from when it was handed over.
  private let sweepLimit: Duration
  private let sweepWatch: Duration
  /// For each slot handed to the sweep, when its watch ends and when its kills stop, in nanoseconds by ``timer``,
  /// and whom to tell what became of it.
  private let sweepWatchEnds: Slots
  private let sweepEnds: Slots
  private let sweepTold = Mutex<[Int: SweepTold]>([:])
  /// Whether the sweep is running, or about to: it runs on one thread at a time, whatever it sweeps.
  private let sweeping = Atomic(false)
  private let sweeper = DispatchQueue(label: "cerebryte.tui.sweep", qos: .userInteractive)

  init(
    signals: ProcessSignals = .system, timer: KillTimer = .system,
    groupKillLimit: Duration = ChildProcess.standardGroupKillLimit,
    exitWaitLimit: Duration = ChildProcess.standardExitWaitLimit,
    endingKillLimit: Duration = ChildGroups.standardEndingKillLimit,
    sweepLimit: Duration = ChildGroups.standardSweepLimit,
    sweepWatch: Duration = ChildGroups.standardSweepWatch,
    leftRunning: @escaping @Sendable (Int) -> Void = { _ in }
  ) {
    slots = Slots { _ in Atomic(Self.free) }
    sweepWatchEnds = Slots { _ in Atomic(0) }
    sweepEnds = Slots { _ in Atomic(0) }
    self.signals = signals
    self.timer = timer
    self.groupKillLimit = groupKillLimit
    self.exitWaitLimit = exitWaitLimit
    self.endingKillLimit = endingKillLimit
    self.sweepLimit = sweepLimit
    self.sweepWatch = sweepWatch
    self.leftRunning = leftRunning
  }

  /// A free slot, now reserved; nil when every one is taken, or once the client is ending. The groups held whose
  /// leaders may be done with are looked at again first (``lookAgainAtHeldGroups(notReaped:)``), telling `notReaped`
  /// of a parked leader left unreaped.
  func reserve(notReaped: () -> Void = {}) -> Int? {
    guard endingDeadline.load(ordering: .sequentiallyConsistent) == Self.notEnding else { return nil }
    lookAgainAtHeldGroups(notReaped: notReaped)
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
      guard Self.holdsARunningGroup(held) else { return false }
      if exchange(slot, from: held, to: held + Self.parked) { return true }
    }
  }

  /// Hands the group held in `slot`, whose leader its run killed and has seen exit, unreaped, to the sweep, and gives
  /// the slot up: the sweep repeats the group's kills, as the ending does, until nothing is left in it and
  /// ``standardSweepWatch`` has passed, or ``standardSweepLimit`` has, then frees the slot and reaps the leader. It
  /// tells `finishedOff` when its kills reached a process and the group then emptied, and `leftRunning` how many
  /// processes were left when they did not, leaving the group parked, for the client's ending or a later
  /// ``reserve(notReaped:)`` to let go of; and `notReaped` when it left the leader unreaped at the reap's limit. Once
  /// the client is ending, the sweep stops at its next round and leaves the groups it still holds parked, for the
  /// ending to kill, telling none of them; those whose sweeps ended in the round under way as the ending began are
  /// still told. False when the slot holds no group, as once the ending has killed it, so that the caller reaps the
  /// leader and frees the slot.
  func sweep(
    _ slot: Int, leftRunning: @escaping @Sendable (Int) -> Void, finishedOff: @escaping @Sendable () -> Void,
    notReaped: @escaping @Sendable () -> Void = {}
  ) -> Bool {
    startTheSweepsClock(slot)
    guard
      hand(
        slot, to: Self.forTheSweep,
        told: SweepTold(leftRunning: leftRunning, finishedOff: finishedOff, notReaped: notReaped))
    else { return false }
    startSweeping()
    return true
  }

  /// Keeps the group held in `slot`, whose leader its run killed, but gave up waiting for it to exit, and gives the
  /// slot up: the leader is unreaped, as it may still run. A later ``reserve(notReaped:)`` looks at it again, without
  /// waiting, and once it has exited hands its group to the sweep, which tells `leftRunning`, `finishedOff` and
  /// `notReaped` of it as of a group its run handed over (``sweep(_:leftRunning:finishedOff:notReaped:)``); until
  /// then the client's ending kills it. False when the slot holds no group, as once the ending has killed it, so that
  /// the caller frees the slot, and does not reap the leader.
  func keepUnseen(
    _ slot: Int, leftRunning: @escaping @Sendable (Int) -> Void, finishedOff: @escaping @Sendable () -> Void,
    notReaped: @escaping @Sendable () -> Void
  ) -> Bool {
    hand(
      slot, to: Self.killedUnseen,
      told: SweepTold(leftRunning: leftRunning, finishedOff: finishedOff, notReaped: notReaped))
  }

  /// Moves the running group held in `slot` to `tag`, waiting out a signal to it under way, keeping whom the sweep is
  /// to tell what becomes of it; false when the slot holds no running group.
  private func hand(_ slot: Int, to tag: Int, told: SweepTold) -> Bool {
    sweepTold.withLock { $0[slot] = told }
    while true {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      if held == Self.busy {
        usleep(Self.busyPause)
        continue
      }
      guard Self.holdsARunningGroup(held) else {
        sweepTold.withLock { $0[slot] = nil }
        return false
      }
      if exchange(slot, from: held, to: held + tag) { return true }
    }
  }

  /// Sets when the sweep of the group to be handed over in `slot` watches it till, and when its kills stop, from now.
  private func startTheSweepsClock(_ slot: Int) {
    let now = timer.now()
    sweepWatchEnds[slot].store((now + sweepWatch).wholeNanoseconds, ordering: .sequentiallyConsistent)
    sweepEnds[slot].store((now + sweepLimit).wholeNanoseconds, ordering: .sequentiallyConsistent)
  }

  /// Starts the sweep, unless it is running, or about to.
  private func startSweeping() {
    if !sweeping.exchange(true, ordering: .sequentiallyConsistent) {
      sweeper.async { self.sweepUntilNoneLeft() }
    }
  }

  /// Sweeps until no group is left for it, or the client is ending, then stops, unless a group was handed over as
  /// it stopped. The ending kills the groups handed over that it did not take.
  private func sweepUntilNoneLeft() {
    while true {
      sweepRounds()
      sweeping.store(false, ordering: .sequentiallyConsistent)
      // A group handed over after the last round looked, whose sweep found this one still running.
      guard endingDeadline.load(ordering: .sequentiallyConsistent) == Self.notEnding,
        slots.indices.contains(where: { isForTheSweep(slots[$0].load(ordering: .sequentiallyConsistent)) }),
        !sweeping.exchange(true, ordering: .sequentiallyConsistent)
      else { return }
    }
  }

  /// Repeats the kills of every group handed to the sweep, in rounds together, each to its own watch and deadline,
  /// taking each group handed over as a round begins, with whom to tell what becomes of it, and keeping its slot
  /// busy until its last signal, until none is left. A round only signals: once it is over, the slots of the groups
  /// whose sweeps ended in it are let go first, and only then are their leaders reaped and what became of them told,
  /// so that an ending waiting on one of those slots does not wait on the reaps, or on those told. Once the client
  /// is ending, it parks the groups it holds, for the ending to kill, and stops.
  private func sweepRounds() {
    var swept = PerSlot<Swept?>(repeating: nil)
    var active = 0
    while true {
      guard endingDeadline.load(ordering: .sequentiallyConsistent) == Self.notEnding else {
        for slot in slots.indices {
          guard let group = swept[slot]?.group else { continue }
          slots[slot].store(Int(group) + Self.parked, ordering: .sequentiallyConsistent)
        }
        return
      }
      for slot in slots.indices where swept[slot] == nil {
        let held = slots[slot].load(ordering: .sequentiallyConsistent)
        guard isForTheSweep(held), exchange(slot, from: held, to: Self.busy) else { continue }
        let kill = ChildProcess.RepeatedKill(
          until: .nanoseconds(sweepEnds[slot].load(ordering: .sequentiallyConsistent)),
          notBefore: .nanoseconds(sweepWatchEnds[slot].load(ordering: .sequentiallyConsistent)))
        let told = sweepTold.withLock { $0.removeValue(forKey: slot) }
        swept[slot] = Swept(group: Self.group(of: held), kill: kill, told: told)
        active += 1
      }
      guard active > 0 else { return }
      var paused = false
      var ended = PerSlot<(group: Swept, left: Int)?>(repeating: nil)
      for slot in slots.indices {
        guard var group = swept[slot] else { continue }
        switch group.kill.round(signals: signals, timer: timer, eachGroup: { $0(group.group) }) {
        case .pause:
          paused = true
          swept[slot] = group
        case .backOff:
          swept[slot] = group
        case .ended(let left):
          ended[slot] = (group, left)
          swept[slot] = nil
          active -= 1
        }
      }
      for slot in slots.indices {
        guard let (group, left) = ended[slot] else { continue }
        let letGo = left == 0 ? Self.free : Int(group.group) + Self.parked
        slots[slot].store(letGo, ordering: .sequentiallyConsistent)
      }
      for slot in slots.indices {
        guard let (group, left) = ended[slot] else { continue }
        tellWhatBecameOf(group, leaving: left)
      }
      guard active > 0 else { continue }
      if paused { timer.pause() } else { timer.backOff() }
    }
  }

  /// Tells what became of `group`, whose sweep ended leaving `left` processes, once its slot has been let go: parked
  /// when some were left, which is told, or freed when none were. Then the leader, which no slot names any longer
  /// and nothing else reaps, is reaped, and whether the sweep's kills reached a process told.
  private func tellWhatBecameOf(_ group: Swept, leaving left: Int) {
    guard left == 0 else {
      group.told?.leftRunning(left)
      return
    }
    if !ChildProcess.reapExited(group.group) { group.told?.notReaped() }
    if group.kill.reachedAny { group.told?.finishedOff() }
  }

  private func isForTheSweep(_ held: Int) -> Bool { Self.tag(of: held) == Self.forTheSweep }

  /// What is added to the group's id in what a slot holds: 0 for a running group, or none, and one of the tags, as
  /// ``parked``, for a group held after its run. Negative for the slot's other states.
  private static func tag(of held: Int) -> Int { held & ~(parked - 1) }

  /// The group's id in what a slot holds, with its tag taken off.
  private static func group(of held: Int) -> pid_t { pid_t(held & (parked - 1)) }

  /// Whether a slot holding `held` holds a group whose run is under way.
  private static func holdsARunningGroup(_ held: Int) -> Bool { held > 1 && tag(of: held) == 0 }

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

  /// Kills the groups held in `range` and forgets them, waiting out a signal to one under way; a slot that holds
  /// none, as when its group was killed already, is left alone. Each leader must not yet be reaped, though it may
  /// have exited: until it is reaped its pid is no other process's, so no other group can have that id. So each slot
  /// stays busy, which keeps its leader from being reaped, until the last signal is sent. The groups are killed
  /// together until nothing is left in them, or the deadline passes
  /// (``ChildProcess/killedUntilEmpty(signals:timer:until:eachGroup:)``), and how many processes were left is given.
  /// A group with only zombies left, as its unreaped leader is, is reached by none. The leader of a parked group, or
  /// of one handed to the sweep, is reaped at the end, and its slot freed, as no run holds either; one left unreaped
  /// at the reap's limit is told of to none, as the client is ending, and its exit leaves the leader to launchd. So
  /// is the leader of a group kept as not seen to exit, which is looked at once, not waited for, as it may still run.
  private func kill(_ range: Range<Int>, repeatingUntil deadline: Int) -> Int {
    // What each slot held as it was taken, or `free`: a fixed array, as the ending allocates nothing.
    var taken = PerSlot<Int>(repeating: Self.free)
    for slot in range {
      guard let held = take(slot) else { continue }
      taken[slot] = held
    }
    func eachGroup(_ visit: (pid_t) -> Void) {
      for slot in range where taken[slot] != Self.free { visit(Self.group(of: taken[slot])) }
    }
    let left = ChildProcess.killedUntilEmpty(
      signals: signals, timer: timer, until: .nanoseconds(deadline), eachGroup: eachGroup)
    for slot in range where taken[slot] != Self.free {
      let tag = Self.tag(of: taken[slot])
      guard tag != 0 else {
        slots[slot].store(Self.reserved, ordering: .sequentiallyConsistent)
        continue
      }
      let unseen = tag == Self.killedUnseen || tag == Self.parkedUnseen
      ChildProcess.reapExited(Self.group(of: taken[slot]), limit: unseen ? .zero : ChildProcess.reapLimit)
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

  /// Looks again at each group held after its run whose leader may be done with, without waiting. A parked group with
  /// no member left but its leader is let go, and the leader reaped, as there is nothing left in it to kill; a group
  /// still with members stays parked. One whose leader was reported exited but could not be reaped at the reap's
  /// limit is told to `notReaped`, once, and kept (``parkedUnseen``), as its group may still hold members, so the
  /// client's ending must still kill it: from then on, it is let go only once a reap, tried once, takes its leader,
  /// then alone in it.
  /// A group kept as its run gave up waiting for its leader to exit is handed to the sweep once the leader is seen to
  /// exit, and forgotten when the leader is no child any longer.
  private func lookAgainAtHeldGroups(notReaped: () -> Void) {
    for slot in slots.indices {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      let tag = Self.tag(of: held)
      guard held > 1, tag == Self.parked || tag == Self.parkedUnseen || tag == Self.killedUnseen,
        exchange(slot, from: held, to: Self.busy)
      else { continue }
      let leader = Self.group(of: held)
      let next =
        switch tag {
        case Self.killedUnseen: lookAgain(atKilled: slot, leader)
        case Self.parkedUnseen: lookAgain(atParkedUnseen: leader)
        default: lookAgain(atParked: leader, notReaped: notReaped)
        }
      slots[slot].store(next ?? held, ordering: .sequentiallyConsistent)
      if next == Int(leader) + Self.forTheSweep { startSweeping() }
    }
  }

  /// What the slot of a parked group led by `leader` holds next: free once the leader, alone in its group, is reaped;
  /// kept, as its group may still hold members, and told to `notReaped`, when that reap is left at its limit; nil
  /// while members are left.
  private func lookAgain(atParked leader: pid_t, notReaped: () -> Void) -> Int? {
    guard ChildProcess.hasNoMemberBut(leader) else { return nil }
    guard ChildProcess.reapExited(leader) else {
      notReaped()
      return Int(leader) + Self.parkedUnseen
    }
    return Self.free
  }

  /// What the slot of a parked group whose leader was left unreaped holds next: free once the leader, alone in its
  /// group, is reaped, tried once; nil until then.
  private func lookAgain(atParkedUnseen leader: pid_t) -> Int? {
    ChildProcess.hasNoMemberBut(leader) && ChildProcess.reapExited(leader, limit: .zero) ? Self.free : nil
  }

  /// What the slot of a group kept as not seen to exit holds next: the group, handed to the sweep, once its leader is
  /// seen to exit; free, forgetting the group, once the leader is no child any longer, as one reaped elsewhere, whose
  /// group's id may be another's; nil while it has not exited.
  private func lookAgain(atKilled slot: Int, _ leader: pid_t) -> Int? {
    switch ChildProcess.look(atExitOf: leader) {
    case .exited:
      startTheSweepsClock(slot)
      return Int(leader) + Self.forTheSweep
    case .notExited: return nil
    case .failed:
      sweepTold.withLock { $0[slot] = nil }
      return Self.free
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

  /// The system's, for a run's kills and the client's ending's alike: a millisecond between rounds, so that the
  /// processes they kill get the CPU, and 10 ms once they back off, so that counting a member they cannot kill does
  /// not keep the system's process list busy for their whole limit.
  static let system = KillTimer(
    now: elapsed, pause: { _ = usleep(1_000) }, backOff: { _ = usleep(10_000) })

  private static let start = ContinuousClock.now
  private static let elapsed: @Sendable () -> Duration = { ContinuousClock.now - start }
}

extension Duration {
  fileprivate var wholeNanoseconds: Int {
    Int(components.seconds) * 1_000_000_000 + Int(components.attoseconds / 1_000_000_000)
  }
}

/// Whom the sweep tells what became of a group a run handed it.
private struct SweepTold {
  let leftRunning: @Sendable (Int) -> Void
  let finishedOff: @Sendable () -> Void
  let notReaped: @Sendable () -> Void
}

/// A group the sweep holds, and the state of its kills.
private struct Swept {
  let group: pid_t
  var kill: ChildProcess.RepeatedKill
  let told: SweepTold?
}
