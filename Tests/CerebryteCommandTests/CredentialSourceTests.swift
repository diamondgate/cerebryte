import CerebryteAgent
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionClient
import CerebryteTestSupport
import Foundation
import Security
import Synchronization
import Testing

@testable import cerebryte

// MARK: the Keychain

@Test(.timeLimit(.minutes(1))) func missingItemIsNil() async throws {
  let source = KeychainSource(passwords: FakePasswords(), account: "tester", logger: CapturedLog().logger)

  #expect(try await source.credential(for: "anthropic") == nil)
}

@Test(.timeLimit(.minutes(1))) func storedKeyIsAnAPIKey() async throws {
  let key = fakeKey()
  let passwords = FakePasswords()
  try passwords.write(Data(key.utf8), service: KeychainSource.service, account: "tester")
  let source = KeychainSource(passwords: passwords, account: "tester", logger: CapturedLog().logger)

  let credential = try #require(try await source.credential(for: "anthropic"))

  #expect(credential.source == "keychain")
  guard case .apiKey(let value) = credential.kind else { return #expect(Bool(false), "not an API key") }
  #expect(value == key)
  #expect(try await source.credential(for: "other") == nil)
}

/// The operator declined the prompt macOS shows after a rebuild: the chain moves on, and the log says so once.
@Test(.timeLimit(.minutes(1)), arguments: [errSecUserCanceled, errSecAuthFailed])
func refusedAccessIsNilAndLogged(_ status: OSStatus) async throws {
  let passwords = FakePasswords()
  try passwords.write(Data(fakeKey().utf8), service: KeychainSource.service, account: "tester")
  passwords.failReads(with: status)
  let log = CapturedLog()
  let source = KeychainSource(passwords: passwords, account: "tester", logger: log.logger)

  #expect(try await source.credential(for: "anthropic") == nil)
  #expect(try await source.credential(for: "anthropic") == nil)

  let lines = log.lines("tui_keychain_access_refused")
  #expect(lines.count == 1)
  #expect(lines.first?["status"] == "\(status)")
}

/// A write deletes the item and then adds the new one, so the item always gets a new access list. A failed add
/// after the delete is reported, and a failed delete adds nothing.
@Test(.timeLimit(.minutes(1))) func keychainWriteDeletesThenAdds() throws {
  var calls: [String] = []
  try LoginKeychain.replace(
    deleting: {
      calls.append("delete")
      return errSecItemNotFound
    },
    adding: {
      calls.append("add")
      return errSecSuccess
    })
  #expect(calls == ["delete", "add"])

  #expect(throws: KeychainFailure(status: errSecAuthFailed, removedPrevious: true)) {
    try LoginKeychain.replace(deleting: { errSecSuccess }, adding: { errSecAuthFailed })
  }
  #expect(throws: KeychainFailure(status: errSecAuthFailed)) {
    try LoginKeychain.replace(deleting: { errSecItemNotFound }, adding: { errSecAuthFailed })
  }

  calls = []
  #expect(throws: KeychainFailure(status: errSecInteractionNotAllowed)) {
    try LoginKeychain.replace(
      deleting: {
        calls.append("delete")
        return errSecInteractionNotAllowed
      },
      adding: {
        calls.append("add")
        return errSecSuccess
      })
  }
  #expect(calls == ["delete"])
}

@Test(.timeLimit(.minutes(1))) func brokenKeychainThrowsWithoutTheValue() async throws {
  let key = fakeKey()
  let passwords = FakePasswords()
  try passwords.write(Data(key.utf8), service: KeychainSource.service, account: "tester")
  passwords.failReads(with: errSecInteractionNotAllowed)
  let log = CapturedLog()
  let source = KeychainSource(passwords: passwords, account: "tester", logger: log.logger)

  let error = await #expect(throws: KeychainFailure(status: errSecInteractionNotAllowed)) {
    try await source.credential(for: "anthropic")
  }

  var dumped = ""
  dump(error, to: &dumped)
  for text in ["\(String(describing: error))", String(reflecting: error), dumped] {
    #expect(!text.contains(key))
    #expect(!text.contains(String(key.prefix(8))))
  }
  #expect(log.lines("tui_keychain_access_refused").isEmpty)
}

@Test(.timeLimit(.minutes(1))) func malformedStoredKeyThrowsWithoutTheValue() async throws {
  let key = "fake key with spaces"
  let passwords = FakePasswords()
  try passwords.write(Data(key.utf8), service: KeychainSource.service, account: "tester")
  let source = KeychainSource(passwords: passwords, account: "tester", logger: CapturedLog().logger)

  let error = await #expect(throws: CredentialError.invalidValue(source: "keychain")) {
    try await source.credential(for: "anthropic")
  }
  #expect(!"\(String(describing: error))".contains("spaces"))
}

// MARK: ant

@Test(.timeLimit(.minutes(1))) func antMissingIsNil() async throws {
  let empty = try TemporaryDirectory()

  #expect(
    try await AntSource(variables: ["PATH": empty.path], logger: CapturedLog().logger).credential(
      for: "anthropic") == nil)
  #expect(
    try await AntSource(variables: [:], logger: CapturedLog().logger).credential(for: "anthropic") == nil)
}

@Test(.timeLimit(.minutes(1))) func antSignedOutIsNil() async throws {
  let ant = try FakeAnt(prints: "", exitStatus: 1)

  #expect(
    try await AntSource(variables: ["PATH": ant.directory.path], logger: CapturedLog().logger).credential(
      for: "anthropic") == nil)
  #expect(ant.runs == 1)
}

@Test(.timeLimit(.minutes(1))) func antTokenIsBearer() async throws {
  let token = fakeToken()
  let ant = try FakeAnt(prints: token + "\n")
  let source = AntSource(
    variables: ["PATH": "/nonexistent:\(ant.directory.path)"], logger: CapturedLog().logger)

  let credential = try #require(try await source.credential(for: "anthropic"))

  #expect(credential.source == "ant")
  guard case .bearer(let value) = credential.kind else { return #expect(Bool(false), "not a bearer token") }
  #expect(value == token)
  #expect(try await source.credential(for: "other") == nil)
  #expect(ant.runs == 1)
}

@Test(.timeLimit(.minutes(1))) func antTokenIsKeptUntilInvalidated() async throws {
  let ant = try FakeAnt(prints: fakeToken() + "\n")
  let source = AntSource(variables: ["PATH": ant.directory.path], logger: CapturedLog().logger)

  _ = try await source.credential(for: "anthropic")
  _ = try await source.credential(for: "anthropic")
  #expect(ant.runs == 1)

  await source.invalidate(for: "anthropic")
  _ = try await source.credential(for: "anthropic")
  #expect(ant.runs == 2)
}

enum AntGarbage: CaseIterable, Sendable {
  case empty, twoLines, space, escape, overLong, signedOutButTalking, invalidUTF8

  var output: String {
    switch self {
    case .empty: ""
    case .twoLines: "fake-one\nfake-two\n"
    case .space: "fake token\n"
    case .escape: "fake-\u{1B}[2J\n"
    case .overLong: String(repeating: "f", count: 4097) + "\n"
    case .signedOutButTalking: "not signed in\n"
    case .invalidUTF8: "\\377\\376\n"
    }
  }

  var exitStatus: Int32 { self == .signedOutButTalking ? 1 : 0 }
}

@Test(.timeLimit(.minutes(1)), arguments: AntGarbage.allCases)
func antGarbageThrows(_ garbage: AntGarbage) async throws {
  let ant = try FakeAnt(prints: garbage.output, exitStatus: garbage.exitStatus)
  let source = AntSource(variables: ["PATH": ant.directory.path], logger: CapturedLog().logger)

  let error = await #expect(throws: (any Error).self) { try await source.credential(for: "anthropic") }
  #expect(!(error is ProviderError))
  if case .twoLines = garbage { #expect(!"\(String(describing: error))".contains("fake-one")) }
}

/// `ant` gets only what it needs to find its sign-in: never a key or token it would answer from instead.
@Test(.timeLimit(.minutes(1))) func antGetsOnlyItsEnvironment() async throws {
  let ant = try FakeAnt(prints: fakeToken() + "\n")
  let passed = [
    "PATH": ant.directory.path, "HOME": "/fake/home", "XDG_CONFIG_HOME": "/fake/config",
    "ANTHROPIC_PROFILE": "work", "HTTPS_PROXY": "http://proxy.invalid:1",
    "HTTP_PROXY": "http://proxy.invalid:2",
    "NO_PROXY": "localhost", "https_proxy": "http://proxy.invalid:3", "http_proxy": "http://proxy.invalid:4",
    "no_proxy": "127.0.0.1",
  ]
  let withheld = [
    "ANTHROPIC_API_KEY": fakeKey(), "ANTHROPIC_AUTH_TOKEN": fakeToken(),
    "ANTHROPIC_BASE_URL": "http://x.invalid",
    "CEREBRYTE_STATE_DIRECTORY": "/fake/state", "TMPDIR": "/fake/tmp", "USER": "tester", "ALL_PROXY": "x",
  ]

  _ = try await AntSource(variables: passed.merging(withheld) { $1 }, logger: CapturedLog().logger)
    .credential(for: "anthropic")

  #expect(try ant.environment() == passed)
  let partial = try await {
    let ant = try FakeAnt(prints: fakeToken() + "\n")
    _ = try await AntSource(variables: ["PATH": ant.directory.path], logger: CapturedLog().logger).credential(
      for: "anthropic")
    return try ant.environment()
  }()
  #expect(partial.keys.sorted() == ["PATH"])
}

/// A hung `ant` answers nil, so the chain moves on to the environment; the log says so once, and each time is
/// counted. Nothing here depends on how far the fake got before it was killed.
@Test(.timeLimit(.minutes(1))) func antTimedOutIsNilAndLogged() async throws {
  let ant = try FakeAnt(prints: "", hangs: true)
  defer { ant.killLeftovers() }
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .milliseconds(200), logger: log.logger,
    counted: events.count)
  let chain = CredentialChain([
    source, EnvironmentCredentialSource(variables: ["ANTHROPIC_API_KEY": fakeKey()]),
  ])

  #expect(try await chain.credential(for: "anthropic").source == "environment")
  #expect(try await source.credential(for: "anthropic") == nil)

  let lines = log.lines("tui_ant_timed_out")
  #expect(lines.count == 1)
  #expect(lines.first?["timeout_milliseconds"] == "200")
  // Only the timeouts: on a busy Mac, a kill at the timeout may also leave a process in the group past its limit.
  #expect(events.counted.filter { $0 == .timedOut }.count == 2)
}

/// A timeout or a cancel whose kill leaves nothing in `ant`'s group counts no process left running, and logs none.
/// The kills are sent, so `ant` is killed, but each group kill is taken to reach nothing and the count after it to
/// find nothing, whatever a busy Mac has yet to end.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func antKilledLeavingNothingCountsNothingLeftRunning(canceled: Bool) async throws {
  let ant = try FakeAnt(prints: "", hangs: true)
  defer { ant.killLeftovers() }
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _ = kill($0, $1) },
      group: { group, signal in
        _ = killpg(group, signal)
        return false
      },
      members: { _ in 0 }))
  defer { groups.killAll() }
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: canceled ? .seconds(60) : .milliseconds(200),
    logger: log.logger, groups: groups, counted: events.count)

  if canceled {
    let asking = Task { try await source.credential(for: "anthropic") }
    // Long, as a spawn waits behind the rest of the suite under load.
    let child = try await ant.firstPid(within: .seconds(45))
    asking.cancel()
    await #expect(throws: CancellationError.self) { try await asking.value }
    #expect(await isGone(child, within: .seconds(30)))
  } else {
    #expect(try await source.credential(for: "anthropic") == nil)
  }

  #expect(events.counted == (canceled ? [] : [.timedOut]))
  #expect(log.lines("tui_ant_left_running").isEmpty)
}

/// Canceling the task that asks ends the run, and the child is killed and reaped without finishing. The timeout is
/// too long to end the run first: after a cancel that did nothing, the run would end only when the child's 30 s
/// sleep does, with the child then finishing. Nothing here is bounded by elapsed time, which a loaded machine
/// stretches.
@Test(.timeLimit(.minutes(1))) func antCanceledKillsTheChild() async throws {
  let ant = try FakeAnt(prints: "", hangs: true)
  defer { ant.killLeftovers() }
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .seconds(60), logger: CapturedLog().logger)
  let asking = Task { try await source.credential(for: "anthropic") }
  // Long, as a spawn waits behind the rest of the suite under load.
  let child = try await ant.firstPid(within: .seconds(45))

  asking.cancel()
  await #expect(throws: CancellationError.self) { try await asking.value }

  #expect(await isGone(child, within: .seconds(30)))
  #expect(await neverAppears(ant.directory.file("finished"), for: .seconds(2)))
}

/// A kill of `ant` whose sweep still reaches a process in its group once its repeats are over is logged, once, with
/// how many are left, naming none of them. Here every kill of the group is taken to reach one, as a process that
/// forked each time a kill reached it would; the kills are sent all the same, so `ant` is killed, and reaped once
/// its group is let go of, by the next run or the client's ending. The limits, the run's, the sweep's and the
/// ending's, are short, so that the repeats leave the CPU to the rest of the suite. Two canceled lookups log one
/// line, and count two.
@Test(.timeLimit(.minutes(1))) func antLeftRunningByItsKillIsLoggedOnce() async throws {
  let ant = try FakeAnt(prints: "", hangs: true)
  defer { ant.killLeftovers() }
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { _ = kill($0, $1) },
      group: { group, signal in
        _ = killpg(group, signal)
        return true
      }),
    groupKillLimit: .milliseconds(20), endingKillLimit: .milliseconds(20), sweepLimit: .milliseconds(20))
  defer { groups.killAll() }
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .seconds(60), logger: log.logger, groups: groups,
    counted: events.count)

  var children: [pid_t] = []
  for run in 1...2 {
    let asking = Task { try await source.credential(for: "anthropic") }
    // Long, as a spawn waits behind the rest of the suite under load.
    children.append(try await ant.pid(run, within: .seconds(45)))
    asking.cancel()
    await #expect(throws: CancellationError.self) { try await asking.value }
    #expect(await eventually { events.counted.count == run })
  }
  groups.killAll()

  #expect(await areGone(children, within: .seconds(30)))
  let lines = log.lines("tui_ant_left_running")
  #expect(lines.count == 1)
  let members = try #require(lines.first?["members"])
  #expect((Int("\(members)") ?? 0) > 0)
  #expect(events.counted == [.leftRunning, .leftRunning])
}

/// An `ant` interrupted, or timed out, while its subshells are still starting sleepers in its group as fast as they
/// can is killed with everything it started: once the sweep after the run's kill is over, which reaps `ant`, no
/// sleeper or shell is left running in the group, and nothing is warned of. The real kills are sent, at their real
/// limits. The time-out is short enough to come while the sleepers are still being started, the cancel's timeout
/// too long to end the run first.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func antKilledWhileItForksLeavesNothingRunning(interrupted: Bool) async throws {
  let ant = try FakeAnt(prints: "", hangs: true, forking: true)
  defer { ant.killLeftovers() }
  let groups = ChildGroups()
  defer { groups.killAll() }
  let log = CapturedLog()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: interrupted ? .seconds(300) : .milliseconds(400),
    logger: log.logger, groups: groups)
  let asking = Task { try await source.credential(for: "anthropic") }
  let child: pid_t
  if interrupted {
    // Long, as a spawn waits behind the rest of the suite under load.
    child = try await ant.firstPid(within: .seconds(45))
    // Once its first sleeper runs, it is still starting the rest.
    try #require(
      await eventually { shellsAndSleepers(in: child).contains { isRunning($0, as: "/bin/sleep") } })
    asking.cancel()
    await #expect(throws: CancellationError.self) { try await asking.value }
  } else {
    #expect(try await asking.value == nil)
    // On a loaded Mac, the time-out can come before `ant` has noted its pid: it was killed before it started
    // anything, and there is nothing to look for.
    guard let noted = ant.pids.first else { return }
    child = noted
  }
  // `ant` noted its pid as it started, so a process with that pid started later is another. Once the sweep has
  // reaped `ant`, its group's id may be another's, and a process started after the run ended is not one of its.
  let group = NotedGroup(
    id: child,
    leaderStarted: NotedProcess.noted(in: ant.directory.file("pids")).first { $0.pid == child }?.started)
  let ended = microsecondsSince1970()
  defer {
    let left = Set(shellsAndSleepers(in: child))
    for member in group.members(startedBy: ended) where left.contains(member.pid) { member.killIfStillIt() }
  }

  #expect(await isGone(child, within: .seconds(45)))
  #expect(shellsAndSleepers(in: child).isEmpty)
  #expect(log.lines("tui_ant_left_running").isEmpty)
}

/// An `ant` stopped by `SIGTTIN`, as reading the terminal from outside its foreground group stops it, has not exited:
/// the lookup does not take the stop for its answer, 128 plus the signal, but waits on, and an interrupt then kills
/// it with everything in its group, and it is reaped. The interrupt comes later than the read would have gone on
/// after an exit, so that a lookup that took the stop for one would have ended first.
@Test(.timeLimit(.minutes(1))) func antStoppedByTheTerminalIsKilledWhenInterrupted() async throws {
  let ant = try FakeAnt(prints: "", hangs: true)
  defer { ant.killLeftovers() }
  let groups = ChildGroups()
  defer { groups.killAll() }
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .seconds(60), logger: CapturedLog().logger,
    groups: groups)
  let asking = Task { try await source.credential(for: "anthropic") }
  // Long, as a spawn waits behind the rest of the suite under load.
  let child = try await ant.pid(1, within: .seconds(45))
  _ = kill(child, SIGTTIN)
  try #require(await eventually { isStopped(child) })
  try await Task.sleep(for: ChildReading.standard.exitGrace * 4)

  asking.cancel()

  await #expect(throws: CancellationError.self) { try await asking.value }
  #expect(await isGone(child, within: .seconds(45)))
  #expect(shellsAndSleepers(in: child).isEmpty)
}

/// The sleepers and shells running in process group `group`, as the forking fake `ant` starts.
private func shellsAndSleepers(in group: pid_t) -> [pid_t] {
  groupMembers(group).filter { pid in
    ["/bin/sleep", "/bin/sh", "/bin/bash"].contains { isRunning(pid, as: $0) }
  }
}

/// An `ant` that exits with a token but leaves a process holding its output open gives that token. The process runs
/// on until the client's ending kills it. The timeout is longer than the test's limit, so waiting for the end of the
/// output, which comes only after the holder's 120 s sleep, would fail the test.
@Test(.timeLimit(.minutes(1))) func antTokenIsUsedThoughAProcessItLeftHoldsItsOutput() async throws {
  let groups = ChildGroups()
  defer { groups.killAll() }
  let token = fakeToken()
  let ant = try FakeAnt(prints: token + "\n", leaving: .inItsGroup)
  defer { ant.killLeftovers() }
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .seconds(300), logger: CapturedLog().logger,
    groups: groups)

  let credential = try #require(try await source.credential(for: "anthropic"))

  guard case .bearer(let value) = credential.kind else { return #expect(Bool(false), "not a bearer token") }
  #expect(value == token)
  let holder = try #require(try await ant.runningHolders(within: .seconds(45)).first)
  groups.killAll()
  #expect(await isGone(holder.pid, within: .seconds(20)))
}

/// A quit ends the client through `exit`, which kills the process groups of its credential helpers: here one
/// that answered and left a process in its group, and one still running and starting more, so that the kill
/// falls while one is being started. The client is the exit test's process, which holds them in the client's
/// own registry, and tells each group, when its leader started, and its fake's directory on its standard output,
/// with when its ending began and finished. Every sleep is 120 s, longer than the test's limit, so only that kill
/// empties a group in time. Though the client sends itself SIGINT as it kills, as a Ctrl-C once the terminal is let
/// go would, the quit holds to what docs/tui.md promises. Without `tui_quit_left_running`, the groups are empty.
/// With it, as on a Mac too busy for the kill to empty them, the ending had used its whole 3 s of repeated kills
/// first, and the warning counts at least one process, and no fewer than are still running in the groups once the
/// client has exited, of those started before the warning. Fewer may be left later, as killed processes go on
/// exiting, and more, as forks under way at the last kill land, which docs/tui.md accepts: neither is asserted.
@Test(.timeLimit(.minutes(1))) func quittingKillsTheCredentialHelpersGroups() async throws {
  let client = try #require(
    await #expect(
      processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]
    ) {
      try await holdHelpersThenQuit()
    })
  let exited = microsecondsSince1970()
  let output = String(decoding: client.standardOutputContent, as: UTF8.self)
  let told = output.matches(of: /helper (\d+) (\d+|-) ([^\n]+)\n/)
  let groups = told.compactMap { helper in
    pid_t(helper.1).map { NotedGroup(id: $0, leaderStarted: UInt64(helper.2)) }
  }
  // As close to the warning as the test can read it, by pid and start time. The ending reaped each group's leader,
  // so a group whose id is another's by now has none left, and a process started once the client had exited is
  // another's too.
  let runningAtExit = groups.flatMap { $0.members(startedBy: exited) }.filter {
    ChildProcess.hasNotExited($0.pid)
  }
  defer {
    for group in groups { group.killMembers(startedBy: exited) }
    for helper in told { try? FileManager.default.removeItem(atPath: String(helper.3)) }
  }

  try #require(groups.count == 2)
  let warning = String(decoding: client.standardErrorContent, as: UTF8.self)
    .firstMatch(of: /tui_quit_left_running members=(\d+)/)
  guard let warning else {
    #expect(await eventually { groups.allSatisfy { groupMembers($0.id).isEmpty } })
    return
  }
  let began = try #require(output.firstMatch(of: /\nending began after (\d+)\n/).flatMap { Int64($0.1) })
  let finished = try #require(output.firstMatch(of: /\nending finished by (\d+)\n/).flatMap { Int64($0.1) })
  // The 3 s docs/tui.md promises, not the client's own limit, which a change could cut short. Both times bound the
  // ending from outside, so the span is never shorter than the ending was: the tolerance is only for the wall clock
  // they are read by against the ending's own.
  #expect(
    .microseconds(finished - began) >= .seconds(3) - .milliseconds(50), "warned after \(finished - began) µs")
  let members = try #require(Int(warning.1))
  #expect(members >= 1)
  // Only what started before the warning: a fork that lands once the kills are over runs on uncounted, as
  // docs/tui.md accepts. The client can tell the warning's time only once it is written, so this is `finished`, told
  // as the ending returns from writing it, by the clock start times are told by: what started in between, during
  // the write itself, is counted.
  let running = runningAtExit.filter { Int64($0.started) < finished }
  #expect(
    members >= running.count,
    "warned of \(members), \(running.count) started before it running once the client exited")
}

/// Tells, on standard output, a time by which the client's ending had finished, as an exit handler that runs after
/// it: or that it had not yet begun, as a handler that ran before it would find a slot still given.
private func tellWhenTheEndingFinished() {
  let line: String
  if let slot = ChildGroups.running.reserve() {
    ChildGroups.running.release(slot)
    line = "\nending not yet begun\n"
  } else {
    line = "\nending finished by \(microsecondsSince1970())\n"
  }
  _ = line.withCString { write(STDOUT_FILENO, $0, strlen($0)) }
}

/// A flag tests turn on once, read from signal handlers of their own.
private final class Switch: Sendable {
  private let on = Atomic(false)

  var isOn: Bool { on.load(ordering: .sequentiallyConsistent) }

  func turnOn() { on.store(true, ordering: .sequentiallyConsistent) }
}

/// The events of an `ant` a source counted, in order.
private final class AntEvents: Sendable {
  private let events = Mutex<[AntEventLabel]>([])

  var counted: [AntEventLabel] { events.withLock { $0 } }

  var count: @Sendable (AntEventLabel) -> Void { { [self] event in events.withLock { $0.append(event) } } }
}

/// The client of ``quittingKillsTheCredentialHelpersGroups()``: it looks up a credential through each fake as the
/// TUI does, then exits while one helper's leftover and another helper still run, sending itself SIGINT once its
/// exit handler's ending has begun, which it tells by a slot no longer being given.
private func holdHelpersThenQuit() async throws {
  // Before the client's registry is first used, which registers its ending at exit, so that this runs after it.
  _ = atexit { tellWhenTheEndingFinished() }
  func tell(_ group: pid_t, _ ant: FakeAnt) throws {
    try #require(!groupMembers(group).isEmpty)
    // The leader's start, for the test to tell this group from another given its id once the ending has reaped it:
    // "-" for a leader that has exited, as the answered helper's has, whose zombie has no start to read. The test
    // then takes any process running with that pid as another group's.
    let started = startTime(of: group).map(String.init) ?? "-"
    try FileHandle.standardOutput.write(
      contentsOf: Data("\nhelper \(group) \(started) \(ant.directory.path)\n".utf8))
  }

  let answered = try FakeAnt(prints: fakeToken() + "\n", leaving: .inItsGroup)
  let answering = AntSource(variables: ["PATH": answered.directory.path], logger: CapturedLog().logger)
  _ = try #require(try await answering.credential(for: "anthropic"))
  let holder = try #require(try await answered.runningHolders(within: .seconds(45)).first)
  try tell(holder.group, answered)

  let hung = try FakeAnt(prints: "", hangs: true, forking: true)
  let hanging = AntSource(
    variables: ["PATH": hung.directory.path], timeout: .seconds(300), logger: CapturedLog().logger)
  let asking = Task { try await hanging.credential(for: "anthropic") }
  let running = try await hung.firstPid(within: .seconds(45))
  // Once its first sleeper runs, it is still starting the rest.
  try #require(await eventually { groupMembers(running).contains { isRunning($0, as: "/bin/sleep") } })
  try tell(running, hung)
  Thread.detachNewThread {
    // When the last slot given was asked for: a slot is given only before the ending begins, so this was before
    // it, however late the thread runs once the slot is given.
    var given = microsecondsSince1970()
    while true {
      let asked = microsecondsSince1970()
      guard let slot = ChildGroups.running.reserve() else { break }
      ChildGroups.running.release(slot)
      given = asked
      usleep(100)
    }
    try? FileHandle.standardOutput.write(contentsOf: Data("\nending began after \(given)\n".utf8))
    _ = kill(getpid(), SIGINT)
  }
  withExtendedLifetime(asking) { exit(EXIT_SUCCESS) }
}

/// An `ant` its kill does not end, as SIGKILL cannot end one stuck in a hung file system, is given up on once the
/// exit wait limit has passed: each lookup returns, as on a time-out, and the client logs `tui_ant_not_exited` once,
/// with the limit, counting each. The kills are sent only once the lookups are over, by the client's ending, which
/// still holds the groups.
@Test(.timeLimit(.minutes(1))) func antItsKillDoesNotEndIsGivenUpOnAndLoggedOnce() async throws {
  let ant = try FakeAnt(prints: "", hangs: true)
  defer { ant.killLeftovers() }
  let sending = Switch()
  let groups = ChildGroups(
    signals: ProcessSignals(
      process: { pid, signal in if sending.isOn { _ = kill(pid, signal) } },
      group: { group, signal in sending.isOn && killpg(group, signal) == 0 },
      members: { _ in 0 }),
    groupKillLimit: .milliseconds(20), exitWaitLimit: .milliseconds(50), endingKillLimit: .seconds(5))
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .seconds(1), logger: log.logger, groups: groups,
    counted: events.count)

  for _ in 0..<2 {
    #expect(try await source.credential(for: "anthropic") == nil)
  }
  sending.turnOn()
  groups.killAll()

  let lines = log.lines("tui_ant_not_exited")
  #expect(lines.count == 1)
  #expect(lines.first?["wait_milliseconds"] == "50")
  #expect(events.counted == [.notExited, .timedOut, .notExited, .timedOut])
}

/// With every slot held by the group of an `ant` whose kill did not end it, `ant` is not started: the lookup fails
/// as it would with no process to be had, and that is logged and counted. The held leaders are sleepers, whose
/// signals are not sent.
@Test(.timeLimit(.minutes(1))) func antNotStartedWhileKeptGroupsHoldEverySlot() async throws {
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
  let ant = try FakeAnt(prints: fakeToken() + "\n")
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], logger: log.logger, groups: groups, counted: events.count)

  await #expect(throws: ChildProcessFailure.cannotStart(EAGAIN)) {
    try await source.credential(for: "anthropic")
  }

  #expect(ant.runs == 0)
  #expect(log.lines("tui_ant_not_started").count == 1)
  #expect(events.counted == [.notStarted])
}

/// With every slot held by a group that what an earlier run left still runs in, `ant` is not started: the lookup
/// fails as it would with no process to be had, and that is logged once, naming nothing. The sleepers' output goes
/// elsewhere, so each run ends as its shell exits; the ending kills them.
@Test(.timeLimit(.minutes(1))) func antNotStartedWhileEverySlotHoldsLeftoversIsLoggedOnce() async throws {
  let groups = ChildGroups()
  defer { groups.killAll() }
  let directory = try TemporaryDirectory()
  let noted = directory.file("sleepers")
  for _ in 0..<ChildGroups.capacity {
    let ran = try await ChildProcess.run(
      "/bin/sh", ["-c", "/bin/sleep 120 >/dev/null 2>&1 & /bin/echo $! >> '\(noted)'"], environment: [:],
      timeout: .seconds(50), groups: groups)
    try #require(ran.status == 0)
  }
  let sleepers = try String(contentsOfFile: noted, encoding: .utf8).split(separator: "\n").compactMap {
    pid_t($0)
  }
  try #require(sleepers.count == ChildGroups.capacity)
  let ant = try FakeAnt(prints: fakeToken() + "\n")
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], logger: log.logger, groups: groups, counted: events.count)

  for _ in 0..<2 {
    await #expect(throws: ChildProcessFailure.cannotStart(EAGAIN)) {
      try await source.credential(for: "anthropic")
    }
  }

  #expect(ant.runs == 0)
  #expect(log.lines("tui_ant_not_started").map(\.isEmpty) == [true])
  #expect(events.counted == [.notStarted, .notStarted])
  groups.killAll()
  #expect(await areGone(sleepers, within: .seconds(20)))
}

/// An `ant` that leaves a process holding its output open, which nothing kills, is logged once, by a warning that
/// names nothing of the process or what was printed, and counted each time; its token is used all the same.
@Test(.timeLimit(.minutes(1))) func antOutputHeldIsLoggedOnce() async throws {
  let token = fakeToken()
  let ant = try FakeAnt(prints: token + "\n", leaving: .inAGroupOfItsOwn)
  defer { ant.killLeftovers() }
  let log = CapturedLog()
  let events = AntEvents()
  let source = AntSource(
    variables: ["PATH": ant.directory.path], timeout: .seconds(300), logger: log.logger,
    counted: events.count)

  _ = try #require(try await source.credential(for: "anthropic"))
  await source.invalidate(for: "anthropic")
  let credential = try #require(try await source.credential(for: "anthropic"))

  guard case .bearer(let value) = credential.kind else { return #expect(Bool(false), "not a bearer token") }
  #expect(value == token)
  #expect(ant.runs == 2)
  let holders = try await ant.runningHolders(within: .seconds(45))
  try #require(holders.count == 2)
  #expect(holders.allSatisfy { $0.group == $0.pid })
  #expect(log.lines("tui_ant_output_held").map(\.isEmpty) == [true])
  #expect(events.counted == [.outputHeld, .outputHeld])
}

/// The client's chain counts what its `ant` does in the registry `/stats` reads, by event.
@Test(.timeLimit(.minutes(1))) func clientsChainCountsAntsEventsInItsRegistry() async throws {
  let ant = try FakeAnt(prints: fakeToken() + "\n", leaving: .inAGroupOfItsOwn)
  defer { ant.killLeftovers() }
  let registry = MetricRegistry(role: .client, nodeID: nil, startedAt: 0)
  let environment = cerebryte.Environment(
    terminal: TestTerminal(), variables: ["PATH": ant.directory.path], homeDirectory: NSHomeDirectory(),
    wallClock: UnguardedSystemClock(), sleeper: ContinuousClock(), pollInterval: .seconds(2),
    connect: { address, logger in APICarrier(address: address, logger: logger) })
  let chain = TuiConversation.credentials(in: environment, logger: CapturedLog().logger, registry: registry)

  #expect(try await chain.credential(for: "anthropic").source == "ant")
  try #require(try await ant.runningHolders(within: .seconds(45)).count == 1)

  let family = registry.snapshot(collectedAt: 0).families.first {
    $0.name == "cerebryte_tui_ant_events_total"
  }
  #expect(family?.samples.map { [$0.labels: $0.value] } == [[["event": "output_held"]: 1]])
}

// MARK: cerebryte tui credentials

@Test(.timeLimit(.minutes(1))) func credentialsSetRefusesAnArgument() async throws {
  let key = "sk-\(UUID().uuidString)"
  for arguments in [
    ["tui", "credentials", "set", "anthropic", key], ["tui", "credentials", "set", key],
    ["tui", "credentials", "set", "anthropic", "--key=\(key)"],
  ] {
    let store = try CredentialStore()

    let ran = await store.run(arguments)

    #expect(ran.status == 2)
    #expect(!ran.output.contains(key))
    #expect(!ran.error.contains(key))
    #expect(store.passwords.writes == 0)
    #expect(store.prompts == 0)
  }
}

/// A mistyped subcommand repeats nothing of what followed it.
@Test(.timeLimit(.minutes(1))) func mistypedSubcommandRepeatsNoKey() async throws {
  for arguments in [
    ["tui", "credentials", "sett", "anthropic", "sk-test-value"], ["tui", "credentails", "sk-test-value"],
    ["tui", "credentials", "--key", "sk-test-value"],
  ] {
    let store = try CredentialStore()

    let ran = await store.run(arguments)

    #expect(ran.status == 2)
    #expect(!ran.output.contains("sk-test-value"))
    #expect(!ran.error.contains("sk-test-value"))
    #expect(store.prompts == 0)
  }
  #expect(await (try CredentialStore()).run(["tui", "credentials"]).status == 2)
}

@Test(.timeLimit(.minutes(1))) func credentialsSetWritesThePromptedKey() async throws {
  let key = fakeKey()
  let store = try CredentialStore(typed: key)

  let ran = await store.run(["tui", "credentials", "set", "anthropic"])

  #expect(ran.status == 0)
  #expect(store.prompts == 1)
  let account = try #require(KeychainSource.currentAccount())
  #expect(
    try store.passwords.read(service: "cerebryte.provider.anthropic", account: account) == Data(key.utf8))
  #expect(!ran.output.contains(key))
  #expect(!ran.error.contains(key))
}

@Test(.timeLimit(.minutes(1))) func credentialsSetRefusesAnInvalidKey() async throws {
  for typed: String? in [nil, "", "fake key with a space"] {
    let store = try CredentialStore(typed: typed)

    let ran = await store.run(["tui", "credentials", "set", "anthropic"])

    #expect(ran.status == 4)
    #expect(store.passwords.writes == 0)
    if let typed, !typed.isEmpty { #expect(!ran.error.contains(typed)) }
  }
}

@Test(.timeLimit(.minutes(1))) func credentialsUnsetDeletes() async throws {
  let store = try CredentialStore()
  let account = try #require(KeychainSource.currentAccount())
  try store.passwords.write(Data(fakeKey().utf8), service: KeychainSource.service, account: account)

  let ran = await store.run(["tui", "credentials", "unset", "anthropic"])

  #expect(ran.status == 0)
  #expect(try store.passwords.read(service: KeychainSource.service, account: account) == nil)
  #expect(await store.run(["tui", "credentials", "unset", "anthropic"]).status == 0)
}

@Test(.timeLimit(.minutes(1))) func credentialsWithoutAKeychainIsALocalFailure() async throws {
  let store = try CredentialStore()
  for arguments in [
    ["tui", "credentials", "set", "anthropic"], ["tui", "credentials", "unset", "anthropic"],
  ] {
    var environment = store.environment
    environment.genericPasswords = nil
    let terminal = TestTerminal()
    environment.terminal = terminal

    #expect(await Cerebryte.run(arguments, in: environment) == 4)
    #expect(store.prompts == 0)
  }
}

@Test(.timeLimit(.minutes(1))) func credentialsKeychainFailureNamesOnlyTheStatus() async throws {
  let key = fakeKey()
  let store = try CredentialStore(typed: key)
  store.passwords.failWrites(with: errSecInteractionNotAllowed)

  let ran = await store.run(["tui", "credentials", "set", "anthropic"])

  #expect(ran.status == 4)
  #expect(
    ran.error.contains("keychain_failed: OSStatus \(errSecInteractionNotAllowed); nothing was stored\n"))
  #expect(!ran.error.contains(key))
}

/// A write that fails once the key there was deleted says that key is gone.
@Test(.timeLimit(.minutes(1))) func credentialsFailedReplaceSaysThePreviousKeyWasRemoved() async throws {
  let key = fakeKey()
  let store = try CredentialStore(typed: key)
  let account = try #require(KeychainSource.currentAccount())
  try store.passwords.write(Data(fakeKey().utf8), service: KeychainSource.service, account: account)
  store.passwords.failWrites(with: errSecInteractionNotAllowed)

  let ran = await store.run(["tui", "credentials", "set", "anthropic"])

  #expect(ran.status == 4)
  #expect(
    ran.error.contains(
      "keychain_failed: OSStatus \(errSecInteractionNotAllowed); the previous key was removed and nothing new "
        + "was stored\n"))
  #expect(!ran.error.contains(key))
}

// MARK: helpers

private func fakeKey() -> String { "fake-key-\(UUID().uuidString)" }
private func fakeToken() -> String { "fake-token-\(UUID().uuidString)" }

/// Generic passwords in memory, which can be told to fail as a keychain does.
final class FakePasswords: GenericPasswords {
  private struct State {
    var items: [String: Data] = [:]
    var readFailure: OSStatus?
    var writeFailure: OSStatus?
    var writes = 0
  }

  private let state = Mutex(State())

  var writes: Int { state.withLock { $0.writes } }

  func failReads(with status: OSStatus) { state.withLock { $0.readFailure = status } }
  func failWrites(with status: OSStatus) { state.withLock { $0.writeFailure = status } }

  func read(service: String, account: String) throws(KeychainFailure) -> Data? {
    let (failure, item) = state.withLock { ($0.readFailure, $0.items["\(service)/\(account)"]) }
    if let failure { throw KeychainFailure(status: failure) }
    return item
  }

  /// As the login keychain writes: the item there is deleted first, so a failed write has removed it.
  func write(_ value: Data, service: String, account: String) throws(KeychainFailure) {
    let (failure, removed) = state.withLock { state in
      guard let failure = state.writeFailure else { return (OSStatus?.none, false) }
      return (failure, state.items.removeValue(forKey: "\(service)/\(account)") != nil)
    }
    if let failure { throw KeychainFailure(status: failure, removedPrevious: removed) }
    state.withLock { state in
      state.items["\(service)/\(account)"] = value
      state.writes += 1
    }
  }

  func delete(service: String, account: String) throws(KeychainFailure) {
    _ = state.withLock { $0.items.removeValue(forKey: "\(service)/\(account)") }
  }
}

/// `tui credentials` run against fake passwords, with a prompt that answers `typed`.
private final class CredentialStore {
  let passwords = FakePasswords()
  private let home: TemporaryDirectory
  private let prompt: Prompt

  init(typed: String? = nil) throws {
    // Nothing is written there; the environment needs a home all the same.
    home = try TemporaryDirectory()
    prompt = Prompt(typed: typed)
  }

  var prompts: Int { prompt.count }

  var environment: cerebryte.Environment {
    var environment = cerebryte.Environment(
      terminal: TestTerminal(), variables: [:], homeDirectory: home.path, wallClock: UnguardedSystemClock(),
      sleeper: ContinuousClock(), pollInterval: .milliseconds(10),
      connect: { _, _ in fatalError("tui credentials opens no session") })
    environment.genericPasswords = passwords
    environment.readSecret = { [prompt] _ in prompt.answer() }
    return environment
  }

  func run(_ arguments: [String]) async -> Ran {
    let terminal = TestTerminal()
    var environment = environment
    environment.terminal = terminal
    let status = await Cerebryte.run(arguments, in: environment)
    return Ran(status: status, output: terminal.output, error: terminal.error)
  }

  private final class Prompt: Sendable {
    private let typed: String?
    private let asked = Mutex(0)

    init(typed: String?) { self.typed = typed }

    var count: Int { asked.withLock { $0 } }

    func answer() -> Data? {
      asked.withLock { $0 += 1 }
      return typed.map { Data($0.utf8) }
    }
  }
}

/// An `ant` written into a temporary directory: it prints `prints` and exits with `exitStatus` when given
/// `auth print-credentials --access-token`, and notes each run and the environment it got. One that `hangs` notes
/// its pid, then sleeps for 120 s and notes that it finished; one `forking` too has eight subshells of its group
/// start 25 sleepers of 120 s each, one after another, in place of the one sleep. One `leaving` a holder starts a
/// sleeper that holds its output open for 120 s, in its group or in a group of its own, and notes its pid and that
/// group, before it exits.
private final class FakeAnt {
  let directory: TemporaryDirectory

  init(
    prints output: String, exitStatus: Int32 = 0, hangs: Bool = false, forking: Bool = false,
    leaving holder: Holder = .none
  ) throws {
    directory = try TemporaryDirectory()
    let runs = directory.file("runs")
    let environment = directory.file("environment")
    let pids = directory.file("pids")
    let sleep = "/bin/sleep 120 >/dev/null 2>&1"
    let forker = "(i=0; while [ $i -lt 25 ]; do \(sleep) & i=$((i+1)); done; wait) &"
    let sleeping = forking ? Array(repeating: forker, count: 8).joined(separator: "\n") + "\nwait" : sleep
    let ending =
      hangs
      ? "/bin/echo $$ >> '\(pids)'\n\(sleeping)\n/bin/echo done > '\(directory.file("finished"))'"
      : "exit \(exitStatus)"
    let holders = directory.file("holders")
    let leaving =
      switch holder {
      case .none: ""
      case .inItsGroup: "/bin/sleep 120 &\n/bin/echo \"$! $$\" >> '\(holders)'"
      // In a group whose id is its pid.
      case .inAGroupOfItsOwn:
        "'\(try LaunchedExecutable.path(of: "cerebryte-own-group"))' /bin/sleep 120 &\n"
          + "/bin/echo \"$! $!\" >> '\(holders)'"
      }
    let script = """
      #!/bin/sh
      [ "$*" = "auth print-credentials --access-token" ] || exit 64
      /bin/echo run >> '\(runs)'
      /usr/bin/env > '\(environment)'
      printf '\(output.replacingOccurrences(of: "%", with: "%%"))'
      \(leaving)
      \(ending)

      """
    let path = directory.file("ant")
    try Data(script.utf8).write(to: URL(fileURLWithPath: path))
    guard chmod(path, 0o700) == 0 else { throw POSIXError(.EPERM) }
  }

  /// The pid of each hung run, in order.
  var pids: [pid_t] {
    ((try? String(contentsOfFile: directory.file("pids"), encoding: .utf8)) ?? "").split(separator: "\n")
      .compactMap { pid_t($0) }
  }

  /// The first hung run's pid, once it has noted it.
  func firstPid(within limit: Duration) async throws -> pid_t { try await pid(1, within: limit) }

  /// The pid of hung run `run`, counting from 1, once it has noted it.
  func pid(_ run: Int, within limit: Duration) async throws -> pid_t {
    let deadline = ContinuousClock.now + limit
    while pids.count < run, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    return try #require(pids.dropFirst(run - 1).first)
  }

  /// Where a run leaves a holder of its output.
  enum Holder {
    case none, inItsGroup, inAGroupOfItsOwn
  }

  /// The holder each run started, and the group it was started in, once noted.
  var holders: [(pid: pid_t, group: pid_t)] {
    ((try? String(contentsOfFile: directory.file("holders"), encoding: .utf8)) ?? "").split(separator: "\n")
      .compactMap { line in
        let numbers = line.split(separator: " ").compactMap { pid_t($0) }
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
      }
  }

  /// The holders noted so far, waiting for each to run `/bin/sleep`, by when it is in the group it was started in.
  func runningHolders(within limit: Duration) async throws -> [(pid: pid_t, group: pid_t)] {
    let deadline = ContinuousClock.now + limit
    for holder in holders {
      try await waitUntilRunning(holder.pid, as: "/bin/sleep", within: deadline - .now)
      try #require(
        getpgid(holder.pid) == holder.group, "holder \(holder.pid) in group \(getpgid(holder.pid))")
    }
    return holders
  }

  /// Kills any hung run still sleeping, and each holder still in the group it was started in, whatever became of
  /// the test.
  func killLeftovers() {
    for run in NotedProcess.noted(in: directory.file("pids")) where isChildOfThisProcess(run.pid) {
      run.killIfStillIt()
    }
    let noted = NotedProcess.noted(in: directory.file("holders"))
    for holder in holders
    where isRunning(holder.pid, as: "/bin/sleep", waitingForItsExec: .seconds(5))
      && getpgid(holder.pid) == holder.group
    {
      noted.first { $0.pid == holder.pid }?.killIfStillIt()
    }
  }

  var runs: Int {
    (try? String(contentsOfFile: directory.file("runs"), encoding: .utf8))?.split(separator: "\n").count ?? 0
  }

  /// What the last run was given, less what `sh` sets itself.
  func environment() throws -> [String: String] {
    let text = try String(contentsOfFile: directory.file("environment"), encoding: .utf8)
    var variables: [String: String] = [:]
    for line in text.split(separator: "\n") {
      let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      variables[String(parts[0])] = parts.count > 1 ? String(parts[1]) : ""
    }
    for own in ["PWD", "SHLVL", "_", "OLDPWD"] { variables[own] = nil }
    return variables
  }
}
