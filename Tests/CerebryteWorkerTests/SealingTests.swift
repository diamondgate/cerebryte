import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// The engine opens a job's payload with the prekeys it holds; the plaintext is never stored, so every run opens
// the stored spec again.

extension Fleet {
  /// A diagnostic spec by the laptop carrying `box` as its payload, as a hostile submitter might.
  fileprivate func diagnosticSpec(carrying box: Data) throws -> Data {
    let schedule = Schedule(
      jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 30),
      retrySafety: .idempotent,
      maxRuntimeSeconds: 60)
    return try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: box)), by: Fleet.laptop, lifetime: 3600)
  }

  /// The box a spec carries.
  fileprivate func box(of spec: Data) throws -> Data {
    let body = try StrictJSONBody.decode(JobSpecBody.self, from: try SignedObject(parsing: spec).body)
    return try #require(Data(base64Encoded: body.payload))
  }
}

/// A box that names this node and its prekey but does not open under the spec's binding is refused and raised, every
/// time; one sealed to other nodes is refused without an alert.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPayloadThatDoesNotOpenIsRefusedAndRaisedEveryTime() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let fleet = setup.fleet
  var raised: [WorkerAlert] = []
  for _ in 0..<2 {
    let lifted = try fleet.offer(
      try fleet.diagnosticSpec(carrying: try fleet.box(of: try fleet.diagnosticSpec())))
    #expect(try await engine.admit(lifted) == .refused("payload_unseal_failed"))
    raised.append(.payloadUnsealFailed(jobID: lifted.jobID, attempt: 1))
  }
  let elsewhere = try fleet.offer(try fleet.diagnosticSpec(sealedTo: [Fleet.otherMac]))
  #expect(try await engine.admit(elsewhere) == .refused("payload_not_for_this_node"))
  #expect(setup.alerts.all.filter { if case .payloadUnsealFailed = $0 { true } else { false } } == raised)
  #expect(
    setup.log.entries("offer_refused").compactMap { $0.metadata["reason"].map { "\($0)" } }
      == ["payload_unseal_failed", "payload_unseal_failed", "payload_not_for_this_node"])
}

/// A prekey an unfinished attempt was sealed to outlives its deletion time, so the attempt can still be opened.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrekeyIsKeptWhileAnAttemptSealedToItIsUnfinished() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  #expect(try await engine.admit(try setup.fleet.offer(try setup.fleet.diagnosticSpec())) == .admitted)
  setup.fleet.clock.advance(by: TimeInterval(PrekeyVerifier.maximumLifetime + 86_641))
  await engine.watch()
  #expect(FileManager.default.fileExists(atPath: setup.prekeyFiles.path(of: setup.prekeyID)))
  #expect(await engine.prekeyKey(setup.prekeyID) != nil)
  #expect(setup.log.entries("prekey_deleted").isEmpty)
}

/// An attempt told started before a restart opens its stored box again to run; with the prekey gone it cannot, and
/// ends as an infrastructure failure naming why, never run.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAttemptWhosePrekeyIsGoneAfterARestartIsNotRun() async throws {
  let executor = CountingExecutor()
  let setup = try EngineSetup(executor: executor)
  let offer = try await setup.toldStartedBeforeRestart()
  try setup.prekeyFiles.delete(setup.prekeyID)

  let restarted = try setup.engine()
  let running = Task { try? await restarted.run() }
  try await setup.transport.nextHeartbeat().answer(
    .heartbeat(try setup.reply(attempts: [AttemptAnswer(reference: offer.reference, status: .started)])))
  let result = try await setup.transport.next { if case .result = $0 { return true } else { return false } }
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(
    ResultBody.Expected(outcome: body.outcome, exitCode: body.exitCode, reason: body.reason)
      == .init(outcome: .infrastructureFailure, exitCode: nil, reason: "prekey_not_held"))
  #expect(executor.runs == 0)
  running.cancel()
  result.answer(.unreachable)
  _ = await running.value
}
