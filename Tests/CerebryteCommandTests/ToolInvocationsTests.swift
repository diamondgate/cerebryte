import CerebryteAgent
import CerebryteProtocol
import CerebryteSessionClient
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteClient
@testable import CerebryteStorage
@testable import cerebryte

/// The client database locked as another process's command locks it: by a connection of its own, which this
/// process's registry of open databases knows nothing of.
private final class HeldDirectory: Sendable {
  private let held: Mutex<Database?>

  init(_ scene: CommandScene) throws {
    let connection = try Connection.open(
      path: "\(scene.state.path)/\(ClientDatabase.kind.name).sqlite", flags: 0x2 /* read and write */)
    try connection.execute("PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE; COMMIT")
    held = Mutex(Database(connection))
  }

  func release() { held.withLock { $0 = nil } }
}

/// A clock whose sleeps end at once, each counted and handed to `onSleep`.
private final class PauseClock: Clock, Sendable {
  typealias Instant = SteppingClock.Instant

  private let slept = Mutex<[Duration]>([])
  private let onSleep: @Sendable (Int) -> Void

  init(onSleep: @escaping @Sendable (Int) -> Void = { _ in }) { self.onSleep = onSleep }

  var sleeps: [Duration] { slept.withLock { $0 } }
  var now: Instant { Instant(offset: .zero) }
  var minimumResolution: Duration { .zero }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    let count = slept.withLock { slept in
      slept.append(deadline.offset)
      return slept.count
    }
    onSleep(count)
  }
}

/// The lines of standard error the calls handed on.
private final class Lines: Sendable {
  private let held = Mutex<[String]>([])

  var all: [String] { held.withLock { $0 } }

  func add(_ line: String) { held.withLock { $0.append(line) } }
}

private func invocations(
  _ scene: CommandScene, at coordinator: String, terminal: TestTerminal = TestTerminal(),
  lines: Lines = Lines(),
  configure: (inout cerebryte.Environment) -> Void = { _ in }
) throws -> ToolInvocations {
  let options = try GlobalOptions.parse(
    ["--state-directory", scene.state.path, "--coordinator", coordinator])
  var environment = scene.environment(terminal)
  configure(&environment)
  return ToolInvocations(
    global: options, environment: environment, logger: scene.log.logger,
    // The scene's short wait: an open behind one waiting for a lock waits too.
    stateLockWaitMilliseconds: 100, stderrLines: { lines.add($0) })
}

private func listJobs(_ tools: ToolInvocations) async -> Result<Int, Failure> {
  await tools.read { (invocation) async throws(Failure) in
    try await invocation.jobPage(state: nil, band: nil, limit: nil, cursor: nil).jobs.count
  }
}

private func submit(_ tools: ToolInvocations) async throws -> String {
  try await tools.change { (invocation) async throws(Failure) in
    try await invocation.submitDiagnostic(DiagnosticSpec()).jobID
  }.get()
}

private func token<Value>(_ result: Result<Value, Failure>) -> String? {
  guard case .failure(let failure) = result else { return nil }
  return failure.token
}

@Test(.timeLimit(.minutes(1)))
func readRetriesWhileTheDirectoryIsBusy() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let held = try HeldDirectory(scene)
    let pauses = PauseClock { if $0 == 2 { held.release() } }
    let tools = try invocations(scene, at: coordinator) { $0.sleeper = pauses }
    #expect(try await listJobs(tools).get() == 0)
    #expect(pauses.sleeps == [.milliseconds(200), .milliseconds(200)])
  }
}

@Test(.timeLimit(.minutes(1)))
func readGivesUpAsBusy() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let held = try HeldDirectory(scene)
    defer { held.release() }
    let pauses = PauseClock()
    let tools = try invocations(scene, at: coordinator) { $0.sleeper = pauses }
    #expect(token(await listJobs(tools)) == "state_directory_busy")
    #expect(pauses.sleeps.count == 3)
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelDuringABusyReadStopsRetrying() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let held = try HeldDirectory(scene)
    defer { held.release() }
    // The pause is slept in the read's own task, which this cancels.
    let pauses = PauseClock { _ in withUnsafeCurrentTask { $0?.cancel() } }
    let tools = try invocations(scene, at: coordinator) { $0.sleeper = pauses }
    let interrupted = await Task { await listJobs(tools) }.value
    #expect(token(interrupted) == "interrupted")
    #expect(pauses.sleeps.count == 1)
  }
}

@Test(.timeLimit(.minutes(1)))
func toolCallsWaitBrieflyForTheStateLock() async throws {
  let scene = try await CommandScene()
  let tools = ToolInvocations(
    global: try GlobalOptions.parse(["--state-directory", scene.state.path]),
    environment: scene.environment(TestTerminal()), logger: scene.log.logger)
  #expect(tools.environment.stateLockWaitMilliseconds == 250)
}

/// Nothing a command writes reaches the terminal the conversation is drawn on.
@Test(.timeLimit(.minutes(1)))
func commandOutputIsCaptured() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let terminal = TestTerminal()
    let lines = Lines()
    let tools = try invocations(scene, at: coordinator, terminal: terminal, lines: lines)
    _ = try await tools.read { (invocation) async throws(Failure) in
      invocation.print(lines: ["an answer"])
      invocation.warn("first\nsecond \u{1B}[2J")
    }.get()
    #expect(terminal.output.isEmpty)
    #expect(terminal.error.isEmpty)
    #expect(lines.all == ["cerebryte: first", "second ?[2J"])
  }
}

@Test(.timeLimit(.minutes(1)))
func changeIsNotStartedWhileBusy() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let pauses = PauseClock()
    let tools = try invocations(scene, at: coordinator) { $0.sleeper = pauses }
    let id = try await submit(tools)
    let held = try HeldDirectory(scene)
    defer { held.release() }
    let canceled = await tools.change { (invocation) async throws(Failure) in
      try await invocation.cancel(jobID: id).job_id
    }
    #expect(token(canceled) == "state_directory_busy")
    #expect(pauses.sleeps.isEmpty)
    #expect(try await scene.queue.job(id, for: CommandScene.client).state == .queued)
  }
}

@Test(.timeLimit(.minutes(1)))
func changeCanceledBeforeSendingSendsNothing() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let tools = try invocations(scene, at: coordinator)
    let id = try await submit(tools)
    let interrupted = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await tools.change { (invocation) async throws(Failure) in
        try await invocation.cancel(jobID: id).job_id
      }
    }
    let canceled = await interrupted.value
    guard case .failure(let failure) = canceled else {
      Issue.record("not refused: \(canceled)")
      return
    }
    #expect(ToolFailure.outcome(for: failure, sent: false) == .refused(reason: "interrupted"))
    #expect(try await scene.queue.job(id, for: CommandScene.client).state == .queued)
  }
}

@Test(.timeLimit(.minutes(1)))
func sessionOpenedGoesToTheSeam() async throws {
  let scene = try await CommandScene(coordinatorClockOffset: 40)
  try await serving(scene) { coordinator in
    let opened = Mutex<[OpenedSession]>([])
    let lines = Lines()
    let tools = try invocations(scene, at: coordinator, lines: lines) {
      $0.sessionOpened = { session in opened.withLock { $0.append(session) } }
    }
    _ = try await listJobs(tools).get()
    let sessions = opened.withLock { $0 }
    #expect(sessions.count == 1)
    #expect(sessions.first.map { (39...41).contains($0.clockOffsetSeconds) } == true)
    #expect(!lines.all.contains { $0.contains("clock_offset") })
  }
}

@Test(.timeLimit(.minutes(1)))
func cliWarningUnchangedWithoutTheSeam() async throws {
  let scene = try await CommandScene(coordinatorClockOffset: 40)
  try await serving(scene) { coordinator in
    let ran = await scene.run(["whoami"], at: coordinator)
    #expect(ran.status == 0)
    #expect(
      ran.error
        == "cerebryte: clock_offset: the coordinator's clock is 40 s from this one (bound 1 s), more than 5 s; "
        + "check both clocks\n")
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (.refused(reason: "not_permitted", status: 403), false, .refused(reason: "not_permitted")),
    (.refused(reason: "not_permitted", status: 403), true, .refused(reason: "not_permitted")),
    (.refused(reason: "presence_required", status: nil), false, .refused(reason: "presence_required")),
    (.refused(reason: "report_unverified", status: nil), true, .outcomeUnknown()),
    (.outcomeUnknown("unreachable"), false, .outcomeUnknown()),
    (.outcomeUnknown("unreachable"), true, .outcomeUnknown()),
    (.unreachable, false, .refused(reason: "coordinator_unreachable")),
    (.unreachable, true, .refused(reason: "coordinator_unreachable")),
    (.readUnanswered("invalid_response"), false, .refused(reason: "coordinator_unreachable")),
    (.readUnanswered("invalid_response"), true, .outcomeUnknown()),
    (.local("not_enrolled: nothing here"), false, .refused(reason: "not_enrolled")),
    (.local("not_enrolled: nothing here"), true, .refused(reason: "not_enrolled")),
    (
      Failure(.rosterStale), true,
      .refused(
        reason: "the client's roster is out of date; run any cerebryte command after the coordinator "
          + "publishes")
    ),
    (.usage("the job id must be 64 lowercase hex digits"), false, .refused(reason: "usage")),
    (.waitEnded(jobID: "a", deadline: 0), false, .outcomeUnknown()),
    (.noted(.outcomeUnknown("unreachable"), "job a"), false, .outcomeUnknown()),
    (.noted(.unreachable, "job a"), false, .refused(reason: "coordinator_unreachable")),
  ] as [(Failure, Bool, ToolOutcome)])
func failureBecomesTheOutcome(failure: Failure, sent: Bool, outcome: ToolOutcome) {
  #expect(ToolFailure.outcome(for: failure, sent: sent) == outcome)
}
