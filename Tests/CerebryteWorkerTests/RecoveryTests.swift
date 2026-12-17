import CerebryteJobs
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
  let running = Task { await restarted.run() }
  let result = try await setup.transport.next { if case .result = $0 { return true } else { return false } }
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(
    ResultBody.Expected(outcome: body.outcome, exitCode: body.exitCode, reason: body.reason)
      == .init(outcome: .infrastructureFailure, exitCode: nil, reason: "worker_restarted"))
  #expect(try setup.attempt(offer.reference)?.phase == .finished)
  #expect(executor.runs == 1)
  running.cancel()
  result.answer(.unreachable)
  _ = await running.value
}

/// An attempt told started whose run never began runs after a restart (Q17), side effects included: the
/// recorded phase proves it never ran.
@Test(.timeLimit(.minutes(1))) func anAttemptToldStartedRunsAfterARestart() async throws {
  let executor = CountingExecutor()
  let setup = try EngineSetup(executor: executor)
  let first = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec(runSeconds: 5, retrySafety: .sideEffects))
  #expect(try await first.admit(offer) == .admitted)
  try setup.database.withConnection { connection throws in
    #expect(try connection.move(offer.reference, from: .admitted, to: .startRequested, at: Fleet.start))
    #expect(try connection.move(offer.reference, from: .startRequested, to: .toldStarted, at: Fleet.start))
  }
  await first.shutdown()

  let restarted = try setup.engine()
  let running = Task { await restarted.run() }
  try await eventually { executor.runs == 1 }
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
  running.cancel()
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
  let running = Task { await restarted.run() }
  let heartbeat = try await setup.transport.nextHeartbeat()
  #expect(try heartbeat.body(HeartbeatBody.self).running == [asked.reference])
  #expect(try setup.attempt(admitted.reference)?.phase == .dropped)
  #expect(try setup.events().contains { $0.event == .dropped && $0.reason == "worker_restarted" })
  heartbeat.answer(
    .heartbeat(try setup.reply(attempts: [AttemptAnswer(reference: asked.reference, status: .started)])))
  try await eventually { try setup.attempt(asked.reference)?.phase == .executing }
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
  let running = Task { await restarted.run() }
  let result = try await setup.transport.next { if case .result = $0 { return true } else { return false } }
  #expect(result.request.object == lost.request.object)
  result.answer(.accepted)
  try await eventually { try setup.database.withConnection { try $0.pendingResults() }.isEmpty }
  running.cancel()
  _ = await running.value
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
