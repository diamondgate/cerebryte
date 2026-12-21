import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// The worker's families of the catalogue, each counted at the event it names (docs/operations.md, "Worker
// metrics"). Restart recoveries are counted in RecoveryTests, resends where each request is sent again, and memory
// pressure and swap in MemoryWatchTests.

/// The capacity the worker reports is gauged from the start, before any heartbeat.
@Test(.timeLimit(.minutes(1))) func theWorkersCapacityIsGaugedAtStart() throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  #expect(
    engine.metrics.value(MetricCatalogue.workerCapacityMemoryBytes) == Double(setup.capacity.memoryBytes))
  #expect(engine.metrics.value(MetricCatalogue.workerCapacityCpuMillis) == Double(setup.capacity.cpuMillis))
  #expect(engine.metrics.value(MetricCatalogue.workerAttemptsRunning) == 0)
  #expect(engine.metrics.value(MetricCatalogue.workerOutboxResults) == nil)
}

/// An offer admitted counts as `admitted`; one refused counts under its reason, and, when the verifier refused the
/// job spec, as a verification failure of a `job-spec`. A refusal for the worker's own room is not one.
@Test(.timeLimit(.minutes(1))) func offersAreCountedByResultAndReason() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  #expect(try await engine.admit(try setup.fleet.offer(try setup.fleet.diagnosticSpec())) == .admitted)
  let notOurs = try setup.fleet.offer(try setup.fleet.diagnosticSpec(sealedTo: [Fleet.otherMac]))
  let refused = try await engine.admit(notOurs)
  let tooBig = try setup.fleet.offer(try setup.fleet.diagnosticSpec(memoryBytes: 64 << 30))
  #expect(try await engine.admit(tooBig) == .refused("insufficient_capacity"))
  guard case .refused(let reason) = refused else {
    Issue.record("an offer sealed to another node was \(refused)")
    return
  }
  let offers = engine.metrics.series(MetricCatalogue.workerOffersTotal)
  #expect(offers[["result": "admitted", "reason": "none"]] == 1)
  #expect(offers[["result": "refused", "reason": reason]] == 1)
  #expect(offers[["result": "refused", "reason": "insufficient_capacity"]] == 1)
  #expect(
    engine.metrics.series(MetricCatalogue.workerVerificationFailuresTotal)
      == [["object_type": "job-spec", "reason": reason]: 1])
}

/// The same offer again is a duplicate: counted once.
@Test(.timeLimit(.minutes(1))) func aDuplicateOfferIsNotCountedAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  #expect(try await engine.admit(offer) == .duplicate)
  #expect(
    engine.metrics.series(MetricCatalogue.workerOffersTotal) == [["result": "admitted", "reason": "none"]: 1])
}

/// A relayed cancel that fails its checks is a verification failure of a `job-cancel`, every time.
@Test(.timeLimit(.minutes(1))) func aCancelNotObeyedIsAVerificationFailure() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  for byte in UInt8(1)...2 {
    try await setup.heartbeatRound(
      engine,
      reply: try setup.reply(attempts: [
        AttemptAnswer(reference: offer.reference, status: .stop(.cancelled, cancel: Data([byte])))
      ]))
  }
  #expect(
    engine.metrics.series(MetricCatalogue.workerVerificationFailuresTotal)
      == [["object_type": "job-cancel", "reason": "malformed"]: 2])
}

/// A result sent again counts under the reason the last send did not settle: no answer, or a refusal that asks
/// for it again.
@Test(.timeLimit(.minutes(1))) func resultsSentAgainAreCountedByWhyTheLastSendDidNotSettle() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  _ = try await setup.refusedOffer(on: engine)
  try await setup.nextResult().answer(.unreachable)
  try await setup.advanceSleeper(by: .seconds(1))
  try await setup.nextResult().answer(
    .refused(CoordinatorProblem(status: 503, reason: "store_unavailable", retryAfterSeconds: 3)))
  try await setup.advanceSleeper(by: .seconds(3))
  try await setup.nextResult().answer(.accepted)
  try await eventually {
    engine.metrics.value(MetricCatalogue.workerOutboxRetriesTotal, ["reason": "unreachable"]) == 1
  }
  #expect(
    engine.metrics.series(MetricCatalogue.workerOutboxRetriesTotal)
      == [["reason": "unreachable"]: 1, ["reason": "store_unavailable"]: 1])
}

/// The outbox gauge is the results waiting, as of the worker's last look, every 15 s.
@Test(.timeLimit(.minutes(1))) func theOutboxIsGaugedAtEachWatch() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  _ = try await setup.refusedOffer(on: engine)
  let result = try await setup.nextResult()
  await engine.watch()
  #expect(engine.metrics.value(MetricCatalogue.workerOutboxResults) == 1)
  result.answer(.accepted)
  try await eventually { try setup.database.withConnection { try $0.pendingResults() }.isEmpty }
  await engine.watch()
  #expect(engine.metrics.value(MetricCatalogue.workerOutboxResults) == 0)
}

/// The running gauge follows the attempts running in this process.
@Test(.timeLimit(.minutes(1))) func runningAttemptsAreGauged() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  try await eventually { engine.metrics.value(MetricCatalogue.workerAttemptsRunning) == 1 }
  try await setup.fence(offer, on: engine)
  try await eventually { engine.metrics.value(MetricCatalogue.workerAttemptsRunning) == 0 }
}

/// The time since the coordinator last answered a heartbeat is gauged on the worker's monotonic clock, at each
/// watch, and is 0 once a heartbeat is answered.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsSilenceIsGauged() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  #expect(engine.metrics.value(MetricCatalogue.workerCoordinatorUnansweredSeconds) == 0)
  setup.fleet.clock.advance(by: 86_400)
  setup.clock.advance(by: .seconds(40))
  await engine.watch()
  #expect(engine.metrics.value(MetricCatalogue.workerCoordinatorUnansweredSeconds) == 40)
  try await setup.heartbeatRound(engine, reply: try setup.reply())
  #expect(engine.metrics.value(MetricCatalogue.workerCoordinatorUnansweredSeconds) == 0)
}

/// Every reason the worker refuses an offer or a cancel for has its own label value, so none counts under `other`.
@Test(.timeLimit(.minutes(1))) func everyWorkerRefusalReasonHasItsOwnLabelValue() {
  let reasons: [String] =
    [
      WorkerRefusal.offerMismatch("x"), .staleOffer, .object(.expired), .wrongIdentityKind,
      .body(.unknownField), .invalidBody(.bandNotAllowed), .invalidBody(.invalidBody("x")),
      .sealedPayload(.notSealed), .invalidPayload(InvalidPayload(detail: "x")),
      .nodeNotPermitted(.permissionNotGranted), .labelsNotMatched,
      .submitterNotPermitted(.bindingExpired), .unsupportedTask("x"), .leasesUnavailable,
    ].map(\.reason)
    + [CancelRefusal.jobMismatch, .notOwn, .wrongIdentityKind, .body(.malformedBody)].map(\.reason)
    + [LocalRefusal.insufficientCapacity, .rosterStaleForWork].map(\.rawValue)
  for reason in reasons {
    #expect(![Reason.other, .none].contains(Reason(token: reason)), "\(reason) counts under other")
  }
}
