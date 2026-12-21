import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteWorker

/// A run interrupted by the worker's end may have run in part: after a restart it is reported as an
/// infrastructure failure, never run again.
@Test(.timeLimit(.minutes(1))) func anInterruptedRunIsReportedAfterARestart() async throws {
  let executor = CountingExecutor()
  let setup = try EngineSetup(executor: executor)
  let first = try await setup.readyEngine()
  let offer = try await setup.running(on: first)
  try await eventually { executor.runs == 1 }
  await first.shutdown()

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  let result = try await setup.transport.next { if case .result = $0 { return true } else { return false } }
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(
    ResultBody.Expected(outcome: body.outcome, exitCode: body.exitCode, reason: body.reason)
      == .init(outcome: .infrastructureFailure, exitCode: nil, reason: "worker_restarted"))
  #expect(try setup.attempt(offer.reference)?.phase == .finished)
  #expect(executor.runs == 1)
  #expect(
    restarted.metrics.series(MetricCatalogue.workerRestartRecoveriesTotal) == [["kind": "interrupted_run"]: 1]
  )
  running.cancel()
  result.answer(.unreachable)
  _ = await running.value
}

/// An attempt told started whose run never began runs after a restart, side effects included: the
/// recorded phase proves it never ran. It is listed first, and runs only once the reply says it is still the
/// node's, with no stop for it.
@Test(.timeLimit(.minutes(1))) func anAttemptToldStartedRunsAfterARestartOnceConfirmed() async throws {
  let executor = CountingExecutor()
  let setup = try EngineSetup(executor: executor)
  let offer = try await setup.toldStartedBeforeRestart()

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  let first = try await setup.transport.nextHeartbeat()
  #expect(try first.body(HeartbeatBody.self).running == [offer.reference])
  first.answer(.heartbeat(try setup.reply()))
  try await setup.advanceHeartbeat()
  #expect(executor.runs == 0)
  #expect(try setup.attempt(offer.reference)?.phase == .toldStarted)
  try await setup.transport.nextHeartbeat().answer(
    .heartbeat(try setup.reply(attempts: [AttemptAnswer(reference: offer.reference, status: .started)])))
  try await eventually { executor.runs == 1 }
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
  #expect(
    restarted.metrics.series(MetricCatalogue.workerRestartRecoveriesTotal) == [["kind": "confirmed_start"]: 1]
  )
  running.cancel()
  _ = await running.value
}

/// An attempt told started is never run after a restart when the reply stops it.
@Test(.timeLimit(.minutes(1))) func anAttemptToldStartedAndStoppedIsNotRunAfterARestart() async throws {
  let executor = CountingExecutor()
  let setup = try EngineSetup(executor: executor)
  let offer = try await setup.toldStartedBeforeRestart()

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  try await setup.transport.nextHeartbeat().answer(
    .heartbeat(
      try setup.reply(attempts: [
        AttemptAnswer(reference: offer.reference, status: .stop(.superseded, cancel: nil))
      ])))
  try await eventually { try setup.attempt(offer.reference)?.phase == .fenced }
  #expect(executor.runs == 0)
  #expect(await restarted.awaitingConfirmation.isEmpty)
  #expect(restarted.metrics.series(MetricCatalogue.workerRestartRecoveriesTotal).isEmpty)
  running.cancel()
  _ = await running.value
}

/// A cancel obeyed before the restart stays obeyed: the attempt reports `cancelled`, and is not run.
@Test(.timeLimit(.minutes(1)), arguments: [AttemptPhase.toldStarted, .executing])
func aCancelObeyedBeforeARestartIsReported(phase: AttemptPhase) async throws {
  let executor = CountingExecutor()
  let setup = try EngineSetup(executor: executor)
  let offer = try await setup.toldStartedBeforeRestart()
  try setup.database.withConnection { connection throws in
    if phase == .executing {
      #expect(try connection.move(offer.reference, from: .toldStarted, to: .executing, at: Fleet.start))
    }
    try connection.keepCancel(Data(repeating: 7, count: 32), for: offer.reference)
  }

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  let result = try await setup.transport.next { if case .result = $0 { return true } else { return false } }
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(body.outcome == .cancelled)
  #expect(executor.runs == 0)
  #expect(
    restarted.metrics.series(MetricCatalogue.workerRestartRecoveriesTotal) == [["kind": "cancelled_run"]: 1])
  running.cancel()
  result.answer(.unreachable)
  _ = await running.value
}

/// An attempt admitted whose start was never sent is dropped at restart and not listed; one whose start was sent
/// is listed, and the reply settles it.
@Test(.timeLimit(.minutes(1))) func attemptsNeverToldStartedAreSettledAfterARestart() async throws {
  let setup = try EngineSetup()
  let first = try await setup.readyEngine()
  let admitted = try setup.fleet.offer(try setup.fleet.diagnosticSpec(memoryBytes: 1 << 20))
  #expect(try await first.admit(admitted) == .admitted)
  let asked = try await setup.startRequested(on: first)
  await first.shutdown()

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  let heartbeat = try await setup.transport.nextHeartbeat()
  #expect(try heartbeat.body(HeartbeatBody.self).running == [asked.reference])
  #expect(try setup.attempt(admitted.reference)?.phase == .dropped)
  #expect(try setup.events().contains { $0.event == .dropped && $0.reason == "worker_restarted" })
  heartbeat.answer(
    .heartbeat(try setup.reply(attempts: [AttemptAnswer(reference: asked.reference, status: .started)])))
  try await eventually { try setup.attempt(asked.reference)?.phase == .executing }
  // The start sent before the restart is settled by the reply as any start is: no recovery of the worker's own.
  #expect(
    restarted.metrics.series(MetricCatalogue.workerRestartRecoveriesTotal) == [["kind": "dropped_attempt"]: 1]
  )
  running.cancel()
  _ = await running.value
}

/// A result not answered before the restart is delivered after it.
@Test(.timeLimit(.minutes(1))) func anUnansweredResultIsDeliveredAfterARestart() async throws {
  let setup = try EngineSetup()
  let first = try await setup.readyEngine()
  let offer = try setup.fleet.offer(
    try setup.fleet.diagnosticSpec(task: .unsupported(kind: "shell", members: [:])))
  #expect(try await first.admit(offer) == .refused("unsupported_task"))
  let lost = try await setup.transport.next()
  await first.shutdown()
  lost.answer(.unreachable)

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  let result = try await setup.transport.next { if case .result = $0 { return true } else { return false } }
  #expect(result.request.object == lost.request.object)
  #expect(restarted.metrics.series(MetricCatalogue.workerRestartRecoveriesTotal).isEmpty)
  result.answer(.accepted)
  try await eventually {
    restarted.metrics.value(MetricCatalogue.workerRestartRecoveriesTotal, ["kind": "delivered_result"]) == 1
  }
  running.cancel()
  _ = await running.value
}

extension EngineSetup {
  /// A side-effects attempt told started whose run never began, left by a worker that stopped.
  func toldStartedBeforeRestart() async throws -> Offer {
    let first = try await readyEngine()
    let offer = try fleet.offer(try fleet.diagnosticSpec(runSeconds: 5, retrySafety: .sideEffects))
    #expect(try await first.admit(offer) == .admitted)
    try database.withConnection { connection throws in
      #expect(try connection.move(offer.reference, from: .admitted, to: .startRequested, at: Fleet.start))
      #expect(try connection.move(offer.reference, from: .startRequested, to: .toldStarted, at: Fleet.start))
    }
    await first.shutdown()
    return offer
  }

  /// Moves the sleep clock a heartbeat interval once the running engine's loops all wait.
  func advanceHeartbeat() async throws {
    try await eventually { clock.sleeperCount == 4 }
    clock.advance(by: .seconds(JobObjects.heartbeatInterval))
  }
}

/// Counts the runs it starts, each a diagnostic run on a clock no test moves.
final class CountingExecutor: TaskExecutor {
  private let count = Mutex(0)
  private let clock = ManualSleepClock()

  var runs: Int { count.withLock { $0 } }

  func run(_ task: JobTask) async throws -> Int64 {
    count.withLock { $0 += 1 }
    return try await DiagnosticExecutor(clock: clock).run(task)
  }
}

/// A worker that cannot settle what its last process left refuses to start, naming the error: running on could
/// run an attempt twice or lose a result.
@Test(.timeLimit(.minutes(1))) func aWorkerThatCannotRecoverRefusesToStart() async throws {
  let setup = try EngineSetup()
  let first = try await setup.readyEngine()
  for _ in 1...2 { _ = try await setup.running(on: first) }
  await first.shutdown()
  // The first interrupted run is settled and its result queued; the second fails.
  try setup.database.withConnection { connection throws in
    try connection.run(
      """
      CREATE TEMP TRIGGER broken BEFORE UPDATE ON attempts
      WHEN OLD.job_id = (SELECT max(job_id) FROM attempts)
      BEGIN SELECT RAISE(ABORT, 'broken'); END
      """)
  }

  let restarted = try setup.engine()
  let error = await #expect(throws: WorkerStartError.self) { try await restarted.run() }
  #expect(error.map { "\($0)" }?.contains("broken") == true)
  #expect(setup.log.entries("worker_recovery_failed").count == 1)
  // Nothing goes on: the result queued meanwhile is not sent.
  try await eventually { await restarted.deliveryTask == nil }
  #expect(!setup.transport.hasPending)
}

/// Lock contention is retried a few times on the worker's clock; anything else, or contention that lasts, fails.
@Test(.timeLimit(.minutes(1))) func recoveryRetriesOnlyTransientStoreErrors() async throws {
  let clock = ManualSleepClock()
  let busy = SQLiteError(kind: .busy, code: 5, message: "database is locked")
  // SQLITE_LOCKED is contention too: SQLite reports both as busy.
  let lockedTable = SQLiteError(kind: .busy, code: 6, message: "database table is locked")
  let calls = CallCount()
  let succeeding = Task {
    try await WorkerEngine.retryingTransient(on: clock, random: { 0.5 }) {
      calls.increment()
      if calls.value < WorkerEngine.recoveryAttempts { throw busy }
    }
  }
  for _ in 1..<WorkerEngine.recoveryAttempts {
    try await eventually { clock.sleeperCount == 1 }
    clock.advance(by: .seconds(60))
  }
  try await value(of: succeeding)
  #expect(calls.value == WorkerEngine.recoveryAttempts)

  calls.reset()
  let lasting = Task {
    try await WorkerEngine.retryingTransient(on: clock, random: { 0.5 }) {
      calls.increment()
      throw lockedTable
    }
  }
  for _ in 1..<WorkerEngine.recoveryAttempts {
    try await eventually { clock.sleeperCount == 1 }
    clock.advance(by: .seconds(60))
  }
  await #expect(throws: lockedTable) { try await lasting.value }
  #expect(calls.value == WorkerEngine.recoveryAttempts)

  calls.reset()
  await #expect(throws: StorageError.noSnapshot) {
    try await WorkerEngine.retryingTransient(on: clock, random: { 0.5 }) {
      calls.increment()
      throw StorageError.noSnapshot
    }
  }
  #expect(calls.value == 1)
}

/// A call count shared with the tasks a test starts. A class, so each task captures a reference that is Sendable,
/// rather than a non-copyable local.
private final class CallCount: Sendable {
  private let count = Mutex(0)

  var value: Int { count.withLock { $0 } }
  func increment() { count.withLock { $0 += 1 } }
  func reset() { count.withLock { $0 = 0 } }
}
