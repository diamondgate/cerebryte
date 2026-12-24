import Darwin
import Foundation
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

  /// Runs the program at `path` with `arguments`, in `environment` less what a child is never given (``scrubbed``),
  /// until it exits or `timeout` passes. SIGINT, SIGTERM and SIGHUP are reset to their default action and no
  /// signal is blocked in the child, whatever this process ignores or blocks. The status is the exit code, or 128
  /// plus the signal that ended it. A child still running at the deadline, or printing more than ``outputLimit``,
  /// is killed and reaped, and so is one whose task is canceled, at once.
  ///
  /// The child leads a process group of its own, so that stopping it to kill it never stops a process in this
  /// process's group. It is not the terminal's foreground group: a Ctrl-C or a closed terminal does not reach
  /// it, and reading the terminal would stop it until the deadline. Its group is held in `groups` while it
  /// runs, for the client to kill as it ends (``ChildGroups/killAll()``); with every slot taken, or once the
  /// client is ending, no child is started. Killing it kills what it started too: its group, and what left
  /// the group, found by following the process tree down from it (``killTree(from:maximumPasses:signals:)``).
  /// Once it has exited, and before it is reaped, its group is killed, a second time if it was killed: that reaches
  /// what it left there. A process that has left both its tree and its group, such as one in a group or session of its
  /// own whose parent had exited already, is never found. Such a process may hold the child's output open, so the
  /// output is not read past a kill, nor for more than ``ChildReading/exitGrace`` once the child has exited:
  /// `outputHeld` says the output was still open when that ended the read.
  static func run(
    _ path: String, _ arguments: [String], environment: [String: String], timeout: Duration,
    groups: ChildGroups = .running, reading: ChildReading = .standard
  ) async throws(ChildProcessFailure) -> (status: Int32, stdout: Data, outputHeld: Bool) {
    let given = scrubbed(environment)
    guard let child = RunningChild(groups: groups) else { throw .cannotStart(EAGAIN) }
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
    // So that no other child this process spawns meanwhile holds the pipe open. Not set atomically with the pipe,
    // as macOS has no `pipe2`, but a spawn of ours in that window passes nothing it did not name, by
    // POSIX_SPAWN_CLOEXEC_DEFAULT. Only another kind of spawn could take the pipe, and then the deadline still
    // ends the wait.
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

  /// The status of a child that has exited, which is then reaped; nil while it runs, unless `waiting`. It is seen
  /// to exit before it is reaped, and in between its group is killed and it is forgotten, so that what it left in
  /// its group is killed while the group's id can be no other's, and a cancel never signals its pid once the system
  /// may have given it to another process. A wait that fails forgets it too, without a signal, as it may have been
  /// reaped elsewhere.
  private static func reaped(_ pid: pid_t, _ child: RunningChild, waiting: Bool) throws(ChildProcessFailure)
    -> Int32?
  {
    var info = siginfo_t()
    let options = WEXITED | WNOWAIT | (waiting ? 0 : WNOHANG)
    while waitid(P_PID, id_t(pid), &info, options) != 0 {
      guard errno == EINTR else { throw forgotten(child, after: errno) }
    }
    guard info.si_pid == pid else { return nil }
    child.exited()
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 {
      guard errno == EINTR else { throw forgotten(child, after: errno) }
    }
    return decoded(status)
  }

  /// Forgets the child's pid after a wait that failed with `number`, and gives the failure to throw.
  private static func forgotten(_ child: RunningChild, after number: Int32) -> ChildProcessFailure {
    child.waitFailed()
    return .cannotRead(number)
  }

  /// The exit code, or 128 plus the signal that ended the child, as a shell reports it.
  private static func decoded(_ status: Int32) -> Int32 {
    let signal = status & 0x7F
    return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
  }

  /// Stops the process group `root` leads, then `root` and the processes descended from it, then kills them
  /// all: those found below `root`, children first, then the group, which reaches its members that have left
  /// the tree, then `root`. `root` must not yet be reaped, so that no other group can have its id. Each is
  /// stopped before its children are listed. That narrows two windows without closing them: a fork under way
  /// when its parent is stopped still completes, and a stopped parent blocked in `waitpid` still reaps, which
  /// frees the pid it reaped. The walk ends after two passes in a row, a few milliseconds apart, find no new
  /// process, or after `maximumPasses`, as when one refuses to stop and keeps forking; then what was found is
  /// killed.
  ///
  /// No process in this process's own group is stopped, as one that has joined it may have: it is only
  /// killed. The system hangs up and continues every process in a group that is orphaned while one of its
  /// members is stopped. While `root` lives, its parent, this process, keeps its group from being orphaned,
  /// so `root` is killed last, once the rest of its group has been.
  static func killTree(from root: pid_t, maximumPasses: Int = 32, signals: ProcessSignals = .system) {
    guard isKillable(root) else { return }
    let group = group(ledBy: root)
    if let group { signals.group(group, SIGSTOP) }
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
    if let group { signals.group(group, SIGKILL) }
    signals.process(root, SIGKILL)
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
/// `groups`, are held only until it is about to be reaped, or a wait for it fails, and it is killed, with what it
/// started, at most once while it runs. Its group is killed as it is forgotten after its exit, however it exited,
/// unless the client's ending has killed it already.
final class RunningChild: Sendable {
  private struct State {
    var pid: pid_t?
    var canceled = false
    var killed = false
  }

  private let state = Mutex(State())
  private let groups: ChildGroups
  private let slot: Int

  /// Nil when `groups` has no free slot.
  init?(groups: ChildGroups) {
    guard let slot = groups.reserve() else { return nil }
    self.groups = groups
    self.slot = slot
  }

  var isCanceled: Bool { state.withLock { $0.canceled } }

  /// Whether the child is no longer held: about to be reaped or reaped, or lost to a wait that failed.
  var isForgotten: Bool { state.withLock { $0.pid == nil } }

  /// Notes the spawned child; one whose run was canceled meanwhile is killed now.
  func started(_ pid: pid_t) {
    state.withLock { state in
      state.pid = pid
      groups.hold(pid, in: slot)
      if state.canceled { Self.kill(&state) }
    }
  }

  func cancel() {
    state.withLock { state in
      state.canceled = true
      Self.kill(&state)
    }
  }

  /// Kills the child and what it started, unless it is reaped or killed already.
  func kill() { state.withLock { Self.kill(&$0) } }

  /// Kills what the child left in its group and forgets it, once it has exited but before it is reaped.
  func exited() {
    state.withLock { state in
      state.pid = nil
      groups.killAndForget(slot)
    }
  }

  /// Forgets the child without a signal, after a wait for it failed: it may have been reaped elsewhere.
  func waitFailed() {
    state.withLock { state in
      state.pid = nil
      groups.forget(slot)
    }
  }

  /// Gives back the slot, once the run is over.
  func finished() { state.withLock { _ in groups.release(slot) } }

  private static func kill(_ state: inout State) {
    guard let pid = state.pid, !state.killed else { return }
    state.killed = true
    ChildProcess.killTree(from: pid)
  }
}

/// The process groups of the children running now, for the client to kill as it ends, when a terminating signal
/// leaves it no time to kill each tree (``killAll()``). A child reserves a slot before it is spawned, holds its
/// group there while it runs, and gives the slot back once its run is over. A slot holds a group only until it is
/// killed, by the ending or by the child's exit (``killAndForget(_:)``), or forgotten, so that it is killed once.
/// The slots take no lock and allocate nothing, so that the client's ending never waits on a run.
final class ChildGroups: Sendable {
  private typealias Slots = InlineArray<64, Atomic<pid_t>>

  /// The groups of the children ``ChildProcess`` runs.
  static let running = ChildGroups()
  /// The most children held at once.
  static let capacity = Slots.count

  private static let free: pid_t = 0
  private static let reserved: pid_t = -1
  /// While the slot's group is signaled, so that the group is not forgotten, and its leader not reaped, until the
  /// signal is sent.
  private static let signaling: pid_t = -2

  private let slots: Slots
  /// Set once ``killAll()`` has begun, for good.
  private let ending = Atomic(false)
  private let signals: ProcessSignals

  init(signals: ProcessSignals = .system) {
    slots = Slots { _ in Atomic(Self.free) }
    self.signals = signals
  }

  /// A free slot, now reserved; nil when every one is taken, or once the client is ending.
  func reserve() -> Int? {
    guard !ending.load(ordering: .sequentiallyConsistent) else { return nil }
    for slot in slots.indices where exchange(slot, from: Self.free, to: Self.reserved) { return slot }
    return nil
  }

  /// Holds the group `leader` leads in `slot`, unless no group may be signaled for it
  /// (``ChildProcess/group(ledBy:)``). Once the client is ending, the group is killed at once, as the ending may
  /// have looked at the slot before it was held. `leader` must not yet be reaped.
  func hold(_ leader: pid_t, in slot: Int) {
    guard let group = ChildProcess.group(ledBy: leader) else { return }
    // Sequentially consistent with the ending's, so that one of the two sees the other.
    slots[slot].store(group, ordering: .sequentiallyConsistent)
    if ending.load(ordering: .sequentiallyConsistent) { killAndForget(slot) }
  }

  /// Forgets the group held in `slot`, before its leader is reaped, waiting out a signal to it under way.
  func forget(_ slot: Int) {
    while true {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      if held != Self.signaling, exchange(slot, from: held, to: Self.reserved) { return }
    }
  }

  /// Forgets the group held in `slot`, then frees the slot.
  func release(_ slot: Int) {
    forget(slot)
    slots[slot].store(Self.free, ordering: .sequentiallyConsistent)
  }

  /// Kills every group held, and from now on every group as it is held, and refuses new children. What left a
  /// child's group is not reached. Two endings may run at once, as two terminating signals can: a group the other
  /// is signaling is waited for, so that neither ends the process before it is killed.
  func killAll() {
    ending.store(true, ordering: .sequentiallyConsistent)
    for slot in slots.indices { killAndForget(slot) }
  }

  /// Kills the group held in `slot` and forgets it, waiting out a signal to it under way; nothing when the slot
  /// holds none, as when the group was killed already. Its leader must not yet be reaped, though it may have
  /// exited: until it is reaped its pid is no other process's, so no other group can have that id.
  func killAndForget(_ slot: Int) {
    while true {
      let held = slots[slot].load(ordering: .sequentiallyConsistent)
      if held == Self.signaling { continue }
      guard held > 1 else { return }
      guard exchange(slot, from: held, to: Self.signaling) else { continue }
      signals.group(held, SIGKILL)
      slots[slot].store(Self.reserved, ordering: .sequentiallyConsistent)
      return
    }
  }

  /// Whether `slot` held `expected`, and now holds `desired`.
  private func exchange(_ slot: Int, from expected: pid_t, to desired: pid_t) -> Bool {
    let (exchanged, _) = slots[slot].compareExchange(
      expected: expected, desired: desired, ordering: .sequentiallyConsistent)
    return exchanged
  }
}

/// How a kill sends its signals: to the system, or, in a test, to a record of them.
struct ProcessSignals: Sendable {
  /// Sends a signal to one process.
  var process: @Sendable (pid_t, Int32) -> Void
  /// Sends a signal to every process in a group.
  var group: @Sendable (pid_t, Int32) -> Void

  static let system = ProcessSignals(process: { _ = kill($0, $1) }, group: { _ = killpg($0, $1) })
}
