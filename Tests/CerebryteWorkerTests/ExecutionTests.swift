import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// Told started, the attempt is recorded as executing before the task begins; its exit is a signed result,
/// delivered and answered.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartedAttemptRunsAndReportsItsResult() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec(runSeconds: 5, exitCode: 0))
  #expect(try await engine.admit(offer) == .admitted)
  let start = Task { try await engine.start(offer.reference) }
  let request = try await setup.transport.next()
  // Nothing runs before the coordinator says so.
  #expect(try setup.attempt(offer.reference)?.phase == .startRequested)
  #expect(setup.clock.sleeperCount == 0)
  request.answer(.accepted)
  #expect(try await value(of: start) == .toldStarted)
  // The task's own wait and the runtime limit.
  try await eventually { setup.clock.sleeperCount == 2 }
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
  setup.clock.advance(by: .seconds(5))

  let result = try await setup.transport.next()
  guard case .result(_, let reference) = result.request else {
    Issue.record("not a result")
    return
  }
  #expect(reference == offer.reference)
  #expect(try setup.attempt(offer.reference)?.phase == .finished)
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(body == ResultBody(jobID: offer.jobID, attempt: 1, outcome: .succeeded, exitCode: 0))
  #expect(try result.object.header.expiresAt - result.object.header.issuedAt == 600)
  result.answer(.accepted)
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
  #expect(try setup.database.withConnection { try $0.pendingResults() }.isEmpty)
}

/// How a run ends decides the outcome; at its maximum runtime it is stopped and fails.
@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    (Int64(5), Int64(3), Int64(5), ResultBody.Expected(outcome: .failed, exitCode: 3, reason: nil)),
    (100, 0, 60, .init(outcome: .failed, exitCode: nil, reason: "max_runtime_exceeded")),
    (59, 0, 59, .init(outcome: .succeeded, exitCode: 0, reason: nil)),
  ])
func aRunEndsInItsOutcome(runSeconds: Int64, exitCode: Int64, advance: Int64, expected: ResultBody.Expected)
  async throws
{
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(
    try setup.fleet.diagnosticSpec(runSeconds: runSeconds, exitCode: exitCode, maxRuntimeSeconds: 60))
  try await setup.started(offer, on: engine)
  // The task's own wait and the runtime limit.
  try await eventually { setup.clock.sleeperCount == 2 }
  setup.clock.advance(by: .seconds(advance))
  let result = try await setup.transport.next()
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(
    ResultBody.Expected(outcome: body.outcome, exitCode: body.exitCode, reason: body.reason) == expected)
  result.answer(.accepted)
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
}

/// An executor that fails for reasons not the job's own reports an infrastructure failure; one that reports
/// itself cancelled when nothing stopped it does too, rather than leaving the attempt executing.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [("executor_failed", false), ("executor_cancelled", true)])
func anExecutorFailureIsAnInfrastructureFailure(reason: String, throwsCancellation: Bool) async throws {
  let setup = try EngineSetup(executor: FailingExecutor(throwsCancellation: throwsCancellation))
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  try await setup.started(offer, on: engine)
  let result = try await setup.transport.next()
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(body.outcome == .infrastructureFailure)
  #expect(body.reason == reason)
  result.answer(.accepted)
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
}

struct FailingExecutor: TaskExecutor {
  struct Failure: Error {}
  let throwsCancellation: Bool

  func run(_ task: JobTask) async throws -> Int64 {
    if throwsCancellation { throw CancellationError() }
    throw Failure()
  }
}

extension ResultBody {
  /// The parts of a result a test checks.
  struct Expected: Equatable, Sendable {
    let outcome: Outcome
    let exitCode: Int64?
    let reason: String?
  }
}

extension EngineSetup {
  /// Admits `offer` and answers its start.
  func started(_ offer: Offer, on engine: WorkerEngine) async throws {
    #expect(try await engine.admit(offer) == .admitted)
    let start = Task { try await engine.start(offer.reference) }
    try await transport.next {
      if case .start = $0 { return true }
      return false
    }.answer(.accepted)
    #expect(try await value(of: start) == .toldStarted)
  }
}
